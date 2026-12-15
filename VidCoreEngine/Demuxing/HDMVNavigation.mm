#import "HDMVNavigation.h"

#include <libbluray/bluray.h>
#include <libbluray/keys.h>
#include <libbluray/overlay.h>

#include <algorithm>
#include <cmath>
#include <vector>

@interface HDMVNavigation ()
- (void)updateOverlay:(const BD_OVERLAY *)event;
@property(nonatomic, readwrite, nullable) NSString *playlistID;
@property(nonatomic, readwrite) NSInteger playlistRevision;
@property(nonatomic, readwrite) NSInteger seekRevision;
@property(nonatomic, readwrite) double seekTime;
@property(nonatomic, readwrite) NSInteger overlayRevision;
@property(nonatomic, readwrite, nullable) CGImageRef overlay;
@property(nonatomic, readwrite) BOOL popupMenuAvailable;
@property(nonatomic, readwrite, nullable) NSString *failure;
@end

@implementation HDMVNavigation {
  BLURAY *_disc;
  BLURAY_TITLE_INFO *_title;
  unsigned _playItem;
  unsigned _audioStream;
  unsigned _subtitleStream;
  BOOL _subtitlesEnabled;
  std::vector<uint32_t> _pixels;
  unsigned _width;
  unsigned _height;
  NSTimeInterval _stillDeadline;
  uint32_t _uoMask;    // BD_EVENT_UO_MASK_CHANGED (BLURAY_UO_*).
  BOOL _menuShown;     // BD_EVENT_MENU: interactive graphics menu showing.
  BOOL _popupShown;    // Pop-up toggled on by the viewer.
  double _lastSeconds; // Player position last reported, to spot user seeks.
}

- (instancetype)initWithFolder:(NSURL *)folder error:(NSError **)error {
  self = [super init];
  if (!self) return nil;
  NSURL *root = [folder.lastPathComponent caseInsensitiveCompare:@"BDMV"] == NSOrderedSame
      ? folder.URLByDeletingLastPathComponent : folder;
  _disc = bd_open(root.fileSystemRepresentation, nullptr);
  NSString *failure = nil;
  const BLURAY_DISC_INFO *info = _disc ? bd_get_disc_info(_disc) : nullptr;
  if (!info || !info->bluray_detected || !info->top_menu_supported || !info->num_hdmv_titles ||
      (info->top_menu && info->top_menu->bdj)) {
    failure = @"This folder does not contain a supported HDMV disc menu.";
  } else if (info->aacs_detected && !info->aacs_handled) {
    failure = @"The disc menu cannot be opened because the disc is encrypted.";
  } else {
    bd_get_event(_disc, nullptr);
    bd_register_overlay_proc(_disc, (__bridge void *)self, [](void *handle, const BD_OVERLAY *event) {
      [(__bridge HDMVNavigation *)handle updateOverlay:event];
    });
    if (!bd_play(_disc))
      failure = @"The disc could not start HDMV navigation.";
  }
  if (failure) {
    if (error) *error = [NSError errorWithDomain:@"HDMVNavigation" code:1
                                       userInfo:@{NSLocalizedDescriptionKey: failure}];
    return nil;
  }
  return self;
}

- (void)dealloc {
  if (_title) bd_free_title_info(_title);
  if (_disc) {
    bd_register_overlay_proc(_disc, nullptr, nullptr);
    bd_close(_disc);
  }
  if (_overlay) CGImageRelease(_overlay);
}

- (void)advanceToTime:(double)seconds {
  if (_failure) return;
  if (!std::isfinite(seconds)) seconds = 0;
  // A jump the disc didn't ask for is a viewer seek: move libbluray there so its read-ahead,
  // events and chapter tracking follow the player.
  if (_title && std::fabs(seconds - _lastSeconds) > 1.5)
    bd_seek_time(_disc, uint64_t(std::max(0.0, seconds) * 90000));
  _lastSeconds = seconds;
  if (_title && _playItem < _title->clip_count) {
    const BLURAY_CLIP_INFO &clip = _title->clips[_playItem];
    double elapsed = std::max(0.0, seconds * 90000 - clip.start_time);
    bd_set_scr(_disc, (int64_t)std::min(double(clip.out_time), clip.in_time + elapsed));
  }
  if (_stillDeadline && NSProcessInfo.processInfo.systemUptime >= _stillDeadline) {
    bd_read_skip_still(_disc);
    _stillDeadline = 0;
  }
  unsigned char buffer[6144];
  // Read ahead enough for interactive graphics, with a bounded I/O budget.
  for (int i = 0; i < 128; ++i) {
    BD_EVENT event = {};
    int count = bd_get_event(_disc, &event) ? 0 :
        (bd_tell_time(_disc) > (std::max(0.0, seconds) + 0.30) * 90000
          ? 0 : bd_read_ext(_disc, buffer, sizeof(buffer), &event));
    switch (event.event) {
      case BD_EVENT_PLAYLIST:
        if (_title) bd_free_title_info(_title);
        _title = bd_get_playlist_info(_disc, event.param, bd_get_current_angle(_disc));
        _playItem = 0;
        _playlistID = [NSString stringWithFormat:@"%05u.mpls", event.param];
        ++_playlistRevision;
        _stillDeadline = 0;
        _popupMenuAvailable = NO;
        _popupShown = NO;
        _lastSeconds = 0;
        return;
      case BD_EVENT_POPUP:
        _popupMenuAvailable = event.param != 0;
        if (!_popupMenuAvailable) _popupShown = NO;
        break;
      case BD_EVENT_MENU:
        _menuShown = event.param != 0;
        if (!_menuShown) _popupShown = NO;
        break;
      case BD_EVENT_UO_MASK_CHANGED:
        _uoMask = event.param;
        break;
      case BD_EVENT_AUDIO_STREAM:
        _audioStream = event.param;
        break;
      case BD_EVENT_PG_TEXTST_STREAM:
        _subtitleStream = event.param;
        break;
      case BD_EVENT_PG_TEXTST:
        _subtitlesEnabled = event.param != 0;
        break;
      case BD_EVENT_PLAYITEM:
        _playItem = event.param;
        break;
      case BD_EVENT_SEEK:
        _seekTime = event.param / 45000.0;
        _lastSeconds = _seekTime;
        ++_seekRevision;
        _stillDeadline = 0;
        break;
      case BD_EVENT_STILL_TIME:
        if (event.param && !_stillDeadline)
          _stillDeadline = NSProcessInfo.processInfo.systemUptime + event.param;
        return;
      case BD_EVENT_TITLE:
        if (event.param == 0xffff || event.param == 0) break;
        if (const BLURAY_DISC_INFO *info = bd_get_disc_info(_disc);
            event.param <= info->num_titles && info->titles[event.param] && info->titles[event.param]->bdj) {
          _failure = @"This disc attempted to open a BD-J title.";
          return;
        }
        break;
      case BD_EVENT_ERROR:
      case BD_EVENT_ENCRYPTED:
        _failure = @"The disc could not continue HDMV navigation.";
        return;
      default:
        break;
    }
    if (count < 0) {
      _failure = @"The disc could not continue HDMV navigation.";
      return;
    }
    if (!count && !event.event) return;
  }
}

- (void)notifyPlaybackFinished {
  if (_failure || !_disc || !_title) return;
  [self advanceToTime:(static_cast<double>(_title->duration) / 90000.0) + 1.0];
}

- (int)audioPID {
  if (!_title || _playItem >= _title->clip_count || !_audioStream) return -1;
  const BLURAY_CLIP_INFO &clip = _title->clips[_playItem];
  return _audioStream <= clip.audio_stream_count ? clip.audio_streams[_audioStream - 1].pid : -1;
}

- (int)subtitlePID {
  if (!_subtitlesEnabled || !_title || _playItem >= _title->clip_count || !_subtitleStream) return -1;
  const BLURAY_CLIP_INFO &clip = _title->clips[_playItem];
  return _subtitleStream <= clip.pg_stream_count ? clip.pg_streams[_subtitleStream - 1].pid : -1;
}

- (BOOL)inMenu {
  // A pop-up sits over the title; only a full menu counts as "in a menu".
  return _menuShown && !_popupShown;
}

- (NSInteger)titleNumber {
  if (!_disc || _menuShown) return 0;
  uint32_t title = bd_get_current_title(_disc);
  return title == 0xFFFF ? 0 : NSInteger(title);
}

- (NSInteger)chapterNumber {
  return _disc && _title && !_menuShown ? NSInteger(bd_get_current_chapter(_disc)) + 1 : 0;
}

- (BOOL)canPerformAction:(HDMVMenuAction)action {
  if (_failure || !_disc) return NO;
  switch (action) {
    case HDMVMenuActionTopMenu:
    case HDMVMenuActionRootMenu:
      return !(_uoMask & BLURAY_UO_MENU_CALL);
    case HDMVMenuActionPopup:
      return _popupMenuAvailable;
    case HDMVMenuActionReturn:
      return _popupShown && _popupMenuAvailable;
    case HDMVMenuActionUp:
    case HDMVMenuActionDown:
    case HDMVMenuActionLeft:
    case HDMVMenuActionRight:
    case HDMVMenuActionActivate:
      return _overlay != nullptr;
    case HDMVMenuActionResume:
    case HDMVMenuActionAudioMenu:
    case HDMVMenuActionSubtitleMenu:
    case HDMVMenuActionAngleMenu:
    case HDMVMenuActionChapterMenu:
      return NO; // DVD-only; Blu-ray discs provide these in their own menus.
  }
  return NO;
}

- (BOOL)sendAction:(HDMVMenuAction)action {
  if (![self canPerformAction:action]) return NO;
  switch (action) {
    case HDMVMenuActionTopMenu:
    case HDMVMenuActionRootMenu:
      _popupShown = NO;
      return bd_menu_call(_disc, -1) == 1;
    case HDMVMenuActionPopup:
    case HDMVMenuActionReturn:
      if (bd_user_input(_disc, -1, BD_VK_POPUP) < 0) return NO;
      _popupShown = action == HDMVMenuActionPopup ? !_popupShown : NO;
      return YES;
    case HDMVMenuActionUp: return bd_user_input(_disc, -1, BD_VK_UP) >= 0;
    case HDMVMenuActionDown: return bd_user_input(_disc, -1, BD_VK_DOWN) >= 0;
    case HDMVMenuActionLeft: return bd_user_input(_disc, -1, BD_VK_LEFT) >= 0;
    case HDMVMenuActionRight: return bd_user_input(_disc, -1, BD_VK_RIGHT) >= 0;
    case HDMVMenuActionActivate: return bd_user_input(_disc, -1, BD_VK_ENTER) >= 0;
    default: return NO;
  }
}

- (BOOL)isOperationAllowed:(HDMVUserOperation)operation {
  if (_failure || !_disc) return NO;
  switch (operation) {
    case HDMVUserOperationTimeSearch: return !(_uoMask & BLURAY_UO_TIME_SEARCH_MASK);
    case HDMVUserOperationChapterSearch: return !(_uoMask & BLURAY_UO_CHAPTER_SEARCH);
    case HDMVUserOperationNextChapter: return !(_uoMask & BLURAY_UO_SKIP_TO_NEXT_POINT_MASK);
    case HDMVUserOperationPreviousChapter:
      return !(_uoMask & BLURAY_UO_SKIP_BACK_TO_PREVIOUS_POINT_MASK);
    case HDMVUserOperationAudioChange: return !(_uoMask & BLURAY_UO_PRIMARY_AUDIO_CHANGE_MASK);
    case HDMVUserOperationSubtitleChange: return YES; // libbluray checks on selection.
    case HDMVUserOperationAngleChange: return !(_uoMask & BLURAY_UO_ANGLE_CHANGE_MASK);
  }
  return NO;
}

- (BOOL)selectButtonNumber:(NSInteger)number {
  if (_failure || !_disc || !_overlay || number < 1 || number > 99) return NO;
  // Digit keys select (and, per the disc's IG, may activate) a button.
  NSString *digits = [NSString stringWithFormat:@"%ld", long(number)];
  for (NSUInteger i = 0; i < digits.length; ++i) {
    unichar c = [digits characterAtIndex:i];
    // keys.h numbers BD_VK_0 as "1" ... BD_VK_9 as "0".
    uint32_t key = c == '0' ? BD_VK_9 : uint32_t(BD_VK_0 + (c - '1'));
    if (bd_user_input(_disc, -1, key) < 0) return NO;
  }
  return YES;
}

- (BOOL)playChapter:(NSInteger)chapter operation:(HDMVUserOperation)operation {
  if (![self isOperationAllowed:operation] || !_title || chapter < 1 ||
      chapter > NSInteger(_title->chapter_count))
    return NO;
  // libbluray reports the new position through BD_EVENT_SEEK.
  return bd_seek_chapter(_disc, unsigned(chapter - 1)) >= 0;
}

- (int)streamNumberForPID:(int)pid audio:(BOOL)audio {
  if (!_title || _playItem >= _title->clip_count) return 0;
  const BLURAY_CLIP_INFO &clip = _title->clips[_playItem];
  unsigned count = audio ? clip.audio_stream_count : clip.pg_stream_count;
  const BLURAY_STREAM_INFO *streams = audio ? clip.audio_streams : clip.pg_streams;
  for (unsigned i = 0; i < count; ++i)
    if (streams[i].pid == pid) return int(i + 1);
  return 0;
}

- (BOOL)selectAudioPID:(int)pid {
  int stream = [self streamNumberForPID:pid audio:YES];
  if (!stream || bd_select_stream(_disc, BLURAY_AUDIO_STREAM, unsigned(stream), 1) != 1) return NO;
  _audioStream = unsigned(stream);
  return YES;
}

- (BOOL)selectSubtitlePID:(int)pid {
  if (pid < 0) {
    if (bd_select_stream(_disc, BLURAY_PG_TEXTST_STREAM, _subtitleStream ?: 1, 0) < 0) return NO;
    _subtitlesEnabled = NO;
    return YES;
  }
  int stream = [self streamNumberForPID:pid audio:NO];
  if (!stream || bd_select_stream(_disc, BLURAY_PG_TEXTST_STREAM, unsigned(stream), 1) != 1) return NO;
  _subtitleStream = unsigned(stream);
  _subtitlesEnabled = YES;
  return YES;
}

- (BOOL)selectAngle:(NSInteger)angle {
  return _disc && !_failure && angle >= 1 &&
         [self isOperationAllowed:HDMVUserOperationAngleChange] &&
         bd_select_angle(_disc, unsigned(angle - 1)) >= 0;
}

- (void)hoverAtX:(double)x y:(double)y {
  if (!_width || !_height || !(x >= 0 && x < 1 && y >= 0 && y < 1)) return;
  bd_mouse_select(_disc, -1, (uint16_t)(x * _width), (uint16_t)(y * _height));
}

- (void)clickAtX:(double)x y:(double)y {
  if (!_width || !_height || !(x >= 0 && x < 1 && y >= 0 && y < 1)) return;
  if (bd_mouse_select(_disc, -1, (uint16_t)(x * _width), (uint16_t)(y * _height)) > 0)
    bd_user_input(_disc, -1, BD_VK_MOUSE_ACTIVATE);
}

- (void)publishOverlay {
  if (_overlay) CGImageRelease(_overlay);
  _overlay = nullptr;
  if (!_pixels.empty()) {
    NSData *copy = [NSData dataWithBytes:_pixels.data() length:_pixels.size() * sizeof(uint32_t)];
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)copy);
    CGColorSpaceRef color = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (provider && color)
      _overlay = CGImageCreate(_width, _height, 8, 32, _width * 4, color,
          CGBitmapInfo(kCGImageAlphaPremultipliedFirst) | kCGBitmapByteOrder32Little,
          provider, nullptr, false, kCGRenderingIntentDefault);
    if (provider) CGDataProviderRelease(provider);
    if (color) CGColorSpaceRelease(color);
  }
  ++_overlayRevision;
}

- (void)updateOverlay:(const BD_OVERLAY *)event {
  if (!event || (event->plane == BD_OVERLAY_IG && event->cmd == BD_OVERLAY_CLOSE)) {
    _pixels.clear();
    _width = _height = 0;
    [self publishOverlay];
    return;
  }
  if (event->plane != BD_OVERLAY_IG) return;
  switch (event->cmd) {
    case BD_OVERLAY_INIT:
      if (!event->w || !event->h || event->w > 4096 || event->h > 2160) return;
      _width = event->w;
      _height = event->h;
      _pixels.assign(_width * _height, 0);
      break;
    case BD_OVERLAY_CLEAR:
      std::fill(_pixels.begin(), _pixels.end(), 0);
      break;
    case BD_OVERLAY_WIPE:
      for (unsigned y = event->y; y < std::min(_height, unsigned(event->y + event->h)); ++y)
        if (event->x < _width)
          std::fill_n(_pixels.begin() + y * _width + event->x,
                      std::min(_width - event->x, unsigned(event->w)), 0);
      break;
    case BD_OVERLAY_DRAW: {
      if (!event->img || !event->palette || !event->w || !event->h || _pixels.empty()) return;
      unsigned limit = unsigned(event->w) * event->h;
      unsigned index = 0;
      unsigned lineEnds = 0;
      for (const BD_PG_RLE_ELEM *run = event->img; index < limit; ++run) {
        if (!run->len) {
          if (run->color == 0xffff || ++lineEnds > event->h) break;
          continue;
        }
        if (run->len > limit - index || run->color > 255) break;
        auto entry = event->palette[run->color];
        unsigned alpha = run->color == 255 ? 0 : entry.T;
        int luma = 298 * (entry.Y - 16);
        int cb = entry.Cb - 128, cr = entry.Cr - 128;
        auto premultiply = [alpha](int value) {
          return unsigned(std::clamp((value + 128) >> 8, 0, 255)) * alpha / 255;
        };
        uint32_t pixel = (alpha << 24) | (premultiply(luma + 459 * cr) << 16) |
            (premultiply(luma - 55 * cb - 136 * cr) << 8) | premultiply(luma + 541 * cb);
        unsigned end = index + run->len;
        for (; index < end; ++index) {
          unsigned x = event->x + index % event->w;
          unsigned y = event->y + index / event->w;
          if (x < _width && y < _height) _pixels[y * _width + x] = pixel;
        }
      }
      break;
    }
    case BD_OVERLAY_HIDE:
      std::fill(_pixels.begin(), _pixels.end(), 0);
      [self publishOverlay];
      break;
    case BD_OVERLAY_FLUSH:
      [self publishOverlay];
      break;
  }
}
@end
