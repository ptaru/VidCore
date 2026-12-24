#pragma once

// Included by FFmpegDemuxer.mm. One cursor, serial URLSession delegate queue; condition guards shared
// state; only demux thread waits; a replaced task can never publish stale data.
@interface VCHTTPSource : NSObject <NSURLSessionDataDelegate>
@property(atomic) BOOL useNativeProtocol;
@property(nonatomic, copy) BOOL (^interrupted)(void);
- (instancetype)initWithURL:(NSURL *)url;
- (int)read:(uint8_t *)buffer length:(int)length;
- (int64_t)seek:(int64_t)offset whence:(int)whence;
- (void)stop;
- (NSDictionary<NSString *, NSNumber *> *)statistics;
@end

static constexpr int64_t blockBytes = 1 << 20;
// How long one read rides out an outage before it fails.
static constexpr double outageSeconds = 30;

static BOOL isOutage(NSError *error) {
  if (![error.domain isEqualToString:NSURLErrorDomain]) return NO;
  switch (error.code) {
  case NSURLErrorNetworkConnectionLost:
  case NSURLErrorTimedOut:
  case NSURLErrorNotConnectedToInternet:
  case NSURLErrorCannotConnectToHost:
  case NSURLErrorCannotFindHost:
  case NSURLErrorDNSLookupFailed: return YES;
  default: return NO;
  }
}

@implementation VCHTTPSource {
  NSURL *_url;
  NSURLSession *_session;
  NSURLSessionDataTask *_task;
  NSCondition *_condition;
  NSMutableDictionary<NSNumber *, NSMutableData *> *_blocks;
  NSMutableArray<NSNumber *> *_order;
  NSString *_validator;
  int64_t _cursor, _next, _size, _end;
  BOOL _failed, _paused;
  BOOL _unavailable; // The current request was refused with a status worth retrying.
  double _retryAt, _retryDelay; // Set while attempts fail without delivering anything.
  int64_t _requests, _received, _served, _hits;
  double _started;
}

- (instancetype)initWithURL:(NSURL *)url {
  if ((self = [super init])) {
    _url = url;
    _condition = [NSCondition new];
    _blocks = [NSMutableDictionary dictionary];
    _order = [NSMutableArray array];
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.URLCache = nil;
    config.timeoutIntervalForRequest = 12;
    _session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];
  }
  return self;
}

- (NSDictionary<NSString *, NSNumber *> *)statistics {
  [_condition lock];
  double elapsed = NSProcessInfo.processInfo.systemUptime - _started;
  NSDictionary *snapshot = @{
    @"requests": @(_requests), @"receivedBytes": @(_received),
    @"servedBytes": @(_served), @"cachedBytesServed": @(_hits),
    @"meanBitsPerSecond": @(elapsed > 0 ? _received * 8.0 / elapsed : 0),
    @"aheadBytes": @(MAX(0, _next - _cursor))
  };
  [_condition unlock];
  return snapshot;
}

- (void)stop {
  [_session invalidateAndCancel];
}

- (void)startLockedAt:(int64_t)offset {
  if (_requests++ == 0) _started = NSProcessInfo.processInfo.systemUptime;
  [_task cancel];
  _next = offset;
  _paused = NO;
  _unavailable = NO;
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:_url];
  // Stop before the next cached block, e.g. the MP4 index at the tail.
  int64_t limit = _size;
  for (NSNumber *key in _order) {
    int64_t position = key.longLongValue * blockBytes;
    if (position > offset && position < limit) limit = position;
  }
  NSString *range = limit ? [NSString stringWithFormat:@"bytes=%lld-%lld", offset, limit - 1]
                          : [NSString stringWithFormat:@"bytes=%lld-", offset];
  [request setValue:range forHTTPHeaderField:@"Range"];
  [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
  if (_validator) [request setValue:_validator forHTTPHeaderField:@"If-Range"];
  _task = [_session dataTaskWithRequest:request];
  [_task resume];
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
    didReceiveResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completion {
  NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
  NSString *range = [http valueForHTTPHeaderField:@"Content-Range"];
  NSString *tag = [http valueForHTTPHeaderField:@"ETag"];
  if (!tag || [tag hasPrefix:@"W/"]) tag = [http valueForHTTPHeaderField:@"Last-Modified"];
  int64_t first = 0, last = 0, total = 0;
  [_condition lock];
  BOOL valid = task == _task && http.statusCode == 206 && range &&
      sscanf(range.UTF8String, "bytes %lld-%lld/%lld", &first, &last, &total) == 3 &&
      first == _next && last >= first && last < total && (!_size || total == _size) &&
      (!_validator || [_validator isEqual:tag]);
  if (valid) {
    _size = total;
    _end = last + 1;
    _validator = tag;
  } else if (task == _task && _size &&
             (http.statusCode >= 500 || http.statusCode == 408 || http.statusCode == 429)) {
    _unavailable = YES;
  } else if (task == _task) {
    self.useNativeProtocol = !_size && http.statusCode == 200;
    _failed = YES;
    [_condition signal];
  }
  [_condition unlock];
  completion(valid ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
  [_condition lock];
  if (task == _task && !_failed) {
    if (data.length > (uint64_t)(_end - _next)) _failed = YES;
    _received += data.length;
    NSUInteger used = 0;
    while (!_failed && used < data.length) {
      NSNumber *key = @(_next / blockBytes);
      NSMutableData *block = _blocks[key];
      if (!block) {
        block = [NSMutableData data];
        _blocks[key] = block;
        [_order addObject:key];
        if (_order.count > 128) {
          [_blocks removeObjectForKey:_order.firstObject];
          [_order removeObjectAtIndex:0];
        }
      }
      NSUInteger index = _next % blockBytes;
      NSUInteger count = MIN(data.length - used, blockBytes - index);
      if (index > block.length) { _failed = YES; break; }
      if (index + count > block.length) block.length = index + count;
      memcpy((uint8_t *)block.mutableBytes + index, (const uint8_t *)data.bytes + used, count);
      used += count;
      _next += count;
    }
    // The limit is on time without progress, not on drops over a whole film.
    if (used > 0) _retryAt = _retryDelay = 0;
    if (!_paused && _next - _cursor >= 16 * blockBytes) {
      [_task suspend];
      _paused = YES;
    }
    [_condition signal];
  }
  [_condition unlock];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
  [_condition lock];
  if (task == _task) {
    if (!_size && error.code == NSURLErrorAppTransportSecurityRequiresSecureConnection)
      self.useNativeProtocol = YES;
    _task = nil;
    BOOL transient = _unavailable || isOutage(error) || (!error && _next != _end);
    if (!_failed && _size && transient) {
      // Resume on demand from the first missing byte, preserving the validator: at once, then less and less often.
      _retryAt = NSProcessInfo.processInfo.systemUptime + _retryDelay;
      _retryDelay = MIN(4, MAX(0.25, _retryDelay * 2));
    } else if (error || _next != _end) {
      _failed = YES;
    }
    [_condition signal];
  }
  [_condition unlock];
}

- (int)read:(uint8_t *)buffer length:(int)length {
  [_condition lock];
  int result = AVERROR(EIO);
  BOOL waited = NO;
  double began = NSProcessInfo.processInfo.systemUptime;
  while (!_failed) {
    if (_interrupted()) { result = AVERROR_EXIT; break; }
    if (_size && _cursor >= _size) { result = AVERROR_EOF; break; }
    NSData *block = _blocks[@(_cursor / blockBytes)];
    NSUInteger index = _cursor % blockBytes;
    if (block.length > index) {
      result = (int)MIN((NSUInteger)length, block.length - index);
      memcpy(buffer, (const uint8_t *)block.bytes + index, result);
      _served += result;
      if (!waited) _hits += result;
      _cursor += result;
      if (_paused && _next - _cursor < 8 * blockBytes) {
        [_task resume];
        _paused = NO;
      }
      break;
    }
    double now = NSProcessInfo.processInfo.systemUptime;
    if (_retryAt > 0 && !_task && now - began > outageSeconds) { _failed = YES; break; }
    if (now >= _retryAt && (!_task || _paused || _cursor < _next || _cursor - _next > blockBytes)) {
      // A new block must always be filled from its first unpopulated byte.
      [self startLockedAt:_cursor - (int64_t)index + (int64_t)block.length];
    }
    waited = YES;
    [_condition waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.025]];
  }
  [_condition unlock];
  return result;
}

- (int64_t)seek:(int64_t)offset whence:(int)whence {
  [_condition lock];
  int64_t result = AVERROR(EINVAL);
  whence &= ~AVSEEK_FORCE;
  if (whence == AVSEEK_SIZE) result = _size;
  else if (whence == SEEK_SET || whence == SEEK_CUR || whence == SEEK_END) {
    int64_t base = whence == SEEK_CUR ? _cursor : whence == SEEK_END ? _size : 0;
    int64_t target;
    if (!__builtin_add_overflow(base, offset, &target) && target >= 0) result = _cursor = target;
  }
  [_condition unlock];
  return result;
}
@end
