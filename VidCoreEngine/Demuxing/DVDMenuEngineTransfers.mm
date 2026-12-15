// Clean-room DVD menu shadow-VM engine. See docs/clean-room-dvd-navigation.md.
#import "DVDMenuEngine.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace vidcore::dvdmenu {
namespace {

int audioBaseForCoding(int coding) {
  switch (coding) {
    case 2:
    case 3: return 0x1C0;
    case 4: return 0xA0;
    case 6: return 0x88;
    default: return 0x80;
  }
}

} // namespace

void Engine::saveResume(int cellOverride) {
  resume_.valid = true;
  resume_.domain = domain_;
  resume_.vts = vts_;
  resume_.globalTitle = globalTitle_;
  resume_.vtsTtn = vtsTtn_;
  resume_.pgcn = pgcn_;
  resume_.cell = currentCell();
  resume_.program = program_;
  resume_.cellOverride = cellOverride;
  resume_.position90k = uint64_t(std::max(0.0, titlePositionSeconds_) * 90000.0);
  for (size_t i = 0; i < resume_.sprm.size(); ++i)
    resume_.sprm[i] = vm_.sprm[i];
}

void Engine::setTitlePosition(double seconds) {
  if (!isTitleDomain() || !std::isfinite(seconds))
    return;
  titlePositionSeconds_ = seconds;
  updateTitleCellFromPosition();
}

bool Engine::isUserOpProhibited(UserOp op) const {
  uint32_t bit = uint32_t(1) << int(op);
  if (hasPgc_ && (pgc_.prohibitedOps & bit))
    return true;
  // VOBU_UOP_CTL only applies to the VOBU being presented, which the engine reads
  // itself only in menu domains.
  return isMenuDomain() && lastPci_ && (lastPci_->uopControl & bit);
}

void Engine::doResume(int cellOverride) {
  if (!resume_.valid) {
    Event e;
    e.kind = EventKind::Stopped;
    queue_.push_back(e);
    mode_ = Mode::Stopped;
    return;
  }
  PendingEnter p;
  p.domain = resume_.domain;
  p.vts = resume_.vts;
  p.pgcn = resume_.pgcn;
  p.runPre = false;
  p.globalTitle = resume_.globalTitle;
  p.vtsTtn = resume_.vtsTtn;
  int cell = cellOverride > 0 ? cellOverride
             : resume_.cellOverride > 0 ? resume_.cellOverride
                                       : resume_.cell;
  // A resume cell (CallSS rsm_cell or RSM's own) restarts that cell; otherwise resume
  // at the saved title position.
  p.cell = cellOverride > 0 || resume_.cellOverride > 0 ? cell : 0;
  p.program = resume_.program;
  p.isResume = true;
  p.resumePosition90k = resume_.position90k;
  if (p.cell == 0 && resume_.position90k == 0)
    p.cell = resume_.cell;
  // RSM restores registers saved by CallSS (SPRM 1-8: streams, angle, title/PGC/PTT and
  // highlighted button); SPRM 0 is a player setting and is left alone.
  for (size_t i = 1; i < resume_.sprm.size(); ++i)
    vm_.sprm[i] = resume_.sprm[i];
  pending_ = p;
  mode_ = Mode::NeedEnter;
  resume_.valid = false;
}

void Engine::applyTransfer(const Transfer &t) {
  auto enterTitleEntry = [&](int globalTitle, int vts, int vtsTtn) {
    PendingEnter p;
    p.domain = Domain::Vtst;
    p.vts = vts;
    p.vtsTtn = vtsTtn;
    p.globalTitle = globalTitle;
    p.runPre = true;
    pending_ = p;
    mode_ = Mode::NeedEnter;
  };

  switch (t.kind) {
    case TransferKind::None:
      return;
    case TransferKind::Exit: {
      Event e;
      e.kind = EventKind::Stopped;
      queue_.push_back(e);
      mode_ = Mode::Stopped;
      return;
    }
    case TransferKind::Resume:
      if (t.fromGoUp && !resume_.valid) {
        fail("LinkGoUpPGC has no go-up PGC and no resume point.");
        return;
      }
      doResume(t.rsmCell);
      return;
    case TransferKind::SameDomainPgc: {
      if (t.pgcn <= 0) {
        fail("DVD link has no target PGC.");
        return;
      }
      PendingEnter p;
      p.domain = domain_;
      p.vts = vts_;
      p.pgcn = t.pgcn;
      p.runPre = true;
      p.globalTitle = globalTitle_;
      p.vtsTtn = vtsTtn_;
      pending_ = p;
      mode_ = Mode::NeedEnter;
      return;
    }
    case TransferKind::SameDomainCell:
      if (t.cell < 1 || t.cell > int(pgc_.cells.size()))
        runPostCommands();
      else
        proceedToCell(t.cell);
      return;
    case TransferKind::SameDomainProgram:
      if (t.program < 1 || t.program > int(pgc_.programMap.size()))
        runPostCommands();
      else
        proceedToCell(entryCellForProgram(t.program));
      return;
    case TransferKind::TailPgc:
      runPostCommands();
      return;
    case TransferKind::LinkPttn: {
      if (domain_ != Domain::Vtst) {
        fail("LinkPTTN used outside a title.");
        return;
      }
      int pgcn = 0, pgn = 0;
      if (!disc_->vtsPtt(vts_, vtsTtn_, t.ptt, pgcn, pgn)) {
        fail("The linked chapter was not found on this disc.");
        return;
      }
      PendingEnter p;
      p.domain = Domain::Vtst;
      p.vts = vts_;
      p.pgcn = pgcn;
      p.program = pgn;
      p.runPre = true;
      p.globalTitle = globalTitle_;
      p.vtsTtn = vtsTtn_;
      pending_ = p;
      mode_ = Mode::NeedEnter;
      return;
    }
    case TransferKind::JumpTitle: {
      int vts = 0, vtsTtn = 0;
      if (!disc_->globalTitleLocation(t.titleNumber, vts, vtsTtn)) {
        fail("The jumped-to title was not found on this disc.");
        return;
      }
      enterTitleEntry(t.titleNumber, vts, vtsTtn);
      return;
    }
    case TransferKind::JumpVtsTitle:
      if (vts_ <= 0) {
        fail("JumpVTS_TT used outside a title set.");
        return;
      }
      enterTitleEntry(0, vts_, t.titleNumber);
      // Resolve the global title number for publishing.
      for (int g = 1; g <= 99; ++g) {
        int v = 0, tt = 0;
        if (disc_->globalTitleLocation(g, v, tt) && v == vts_ && tt == t.titleNumber) {
          pending_->globalTitle = g;
          break;
        }
      }
      return;
    case TransferKind::JumpVtsPtt: {
      if (vts_ <= 0) {
        fail("JumpVTS_PTT used outside a title set.");
        return;
      }
      int pgcn = 0, pgn = 0;
      if (!disc_->vtsPtt(vts_, t.titleNumber, t.ptt, pgcn, pgn)) {
        fail("The jumped-to chapter was not found on this disc.");
        return;
      }
      PendingEnter p;
      p.domain = Domain::Vtst;
      p.vts = vts_;
      p.pgcn = pgcn;
      p.program = pgn;
      p.vtsTtn = t.titleNumber;
      p.runPre = true;
      for (int g = 1; g <= 99; ++g) {
        int v = 0, tt = 0;
        if (disc_->globalTitleLocation(g, v, tt) && v == vts_ && tt == t.titleNumber) {
          p.globalTitle = g;
          break;
        }
      }
      pending_ = p;
      mode_ = Mode::NeedEnter;
      return;
    }
    case TransferKind::JumpSsFp: {
      PendingEnter p;
      p.domain = Domain::FirstPlay;
      p.isFirstPlay = true;
      p.runPre = true;
      pending_ = p;
      mode_ = Mode::NeedEnter;
      return;
    }
    case TransferKind::JumpSsVmgmMenu: {
      PendingEnter p;
      p.domain = Domain::Vmgm;
      p.menuType = t.menuType;
      p.runPre = true;
      pending_ = p;
      mode_ = Mode::NeedEnter;
      return;
    }
    case TransferKind::JumpSsVmgmPgc: {
      PendingEnter p;
      p.domain = Domain::Vmgm;
      p.pgcn = t.pgcn;
      p.runPre = true;
      pending_ = p;
      mode_ = Mode::NeedEnter;
      return;
    }
    case TransferKind::JumpSsVtsm: {
      int v = t.vts > 0 ? t.vts : (vts_ > 0 ? vts_ : lastVts_);
      if (v <= 0) {
        fail("JumpSS VTSM has no target title set.");
        return;
      }
      if (t.vtsTitleNumber > 0)
        vm_.sprm[5] = static_cast<uint16_t>(t.vtsTitleNumber);
      PendingEnter p;
      p.domain = Domain::Vtsm;
      p.vts = v;
      p.menuType = t.menuType;
      p.runPre = true;
      pending_ = p;
      mode_ = Mode::NeedEnter;
      return;
    }
    case TransferKind::CallSsFp:
    case TransferKind::CallSsVmgmMenu:
    case TransferKind::CallSsVmgmPgc:
    case TransferKind::CallSsVtsm: {
      if (isTitleDomain())
        saveResume(t.rsmCell);
      Transfer jump = t;
      switch (t.kind) {
        case TransferKind::CallSsFp: jump.kind = TransferKind::JumpSsFp; break;
        case TransferKind::CallSsVmgmMenu: jump.kind = TransferKind::JumpSsVmgmMenu; break;
        case TransferKind::CallSsVmgmPgc: jump.kind = TransferKind::JumpSsVmgmPgc; break;
        default: jump.kind = TransferKind::JumpSsVtsm; break;
      }
      applyTransfer(jump);
      return;
    }
  }
}

int Engine::audioPidForStream(int stream) const {
  if (!hasPgc_ || stream < 0 || stream >= 8)
    return -1;
  uint16_t ctrl = pgc_.audioControl[size_t(stream)];
  if (!(ctrl & 0x8000))
    return -1;
  int physical = (ctrl >> 8) & 0x07;
  int coding = isTitleDomain() ? disc_->titleAudioCoding(vts_, physical)
                               : disc_->menuAudioCoding(domain_ == Domain::Vmgm ? 0 : vts_);
  return coding >= 0 ? audioBaseForCoding(coding) + physical : -1;
}

int Engine::subpictureTrackPhysical(int track) const {
  if (!hasPgc_ || track < 0 || track >= 32)
    return -1;
  const auto &entry = pgc_.subpControl[size_t(track)];
  if (!(entry[0] & 0x80))
    return -1;
  return videoFormat_.aspectCode == 3 ? (entry[1] & 0x1F) : (entry[0] & 0x1F);
}

void Engine::syncStreams() {
  audioPid_ = -1;
  subtitlePid_ = -1;
  activeSubp_ = -1;
  if (!hasPgc_)
    return;
  audioPid_ = audioPidForStream(vm_.sprm[1]);
  uint16_t spstn = vm_.sprm[2];
  int track = spstn & 0x3F;
  bool display = (spstn & 0x40) != 0;
  if (display && track < 32)
    activeSubp_ = subpictureTrackPhysical(track);
  if (isMenuDomain() && activeSubp_ < 0) {
    // Menus need their sub-picture stream for button display even when SPRM 2 says none;
    // use the first available track in the PGC.
    for (int tr = 0; tr < 32; ++tr) {
      int phys = subpictureTrackPhysical(tr);
      if (phys >= 0) {
        activeSubp_ = phys;
        break;
      }
    }
  }
  subtitlePid_ = activeSubp_ >= 0 ? 0x20 + activeSubp_ : -1;
}

void Engine::syncNavTimer() {
  // navTimerTracked_ holds the last armed SetNVTMR generation so countdown writes to
  // SPRM 9 aren't mistaken for a new timer.
  if (navTimerTracked_ == vm_.navTimerGeneration)
    return;
  navTimerTracked_ = vm_.navTimerGeneration;
  uint16_t timer = vm_.sprm[9];
  if (timer == 0) {
    navTimerDeadline_ = -1;
    return;
  }
  double now = vm_.nowSeconds ? vm_.nowSeconds() : 0.0;
  navTimerDeadline_ = now + timer;
}

void Engine::updateNavTimerRegister() {
  // SPRM 9 counts down in whole seconds while the timer runs.
  if (navTimerDeadline_ < 0)
    return;
  double now = vm_.nowSeconds ? vm_.nowSeconds() : 0.0;
  double remaining = std::max(0.0, navTimerDeadline_ - now);
  vm_.sprm[9] = static_cast<uint16_t>(std::min(65535.0, std::ceil(remaining)));
}

bool Engine::pollNavTimer() {
  updateNavTimerRegister();
  if (!isTitleDomain() || navTimerDeadline_ < 0)
    return false;
  double now = vm_.nowSeconds ? vm_.nowSeconds() : 0.0;
  if (now < navTimerDeadline_)
    return false;
  int pgcn = vm_.sprm[10];
  vm_.sprm[9] = 0;
  vm_.sprm[10] = 0;
  navTimerDeadline_ = -1;
  if (pgcn <= 0)
    return false;
  PendingEnter p;
  p.domain = Domain::Vtst;
  p.vts = vts_;
  p.pgcn = pgcn;
  p.runPre = true;
  p.globalTitle = globalTitle_;
  p.vtsTtn = vtsTtn_;
  pending_ = p;
  mode_ = Mode::NeedEnter;
  return true;
}

void Engine::applyHighlight(const PciPacket &pci) {
  int before = vm_.highlightedButton();
  const HighlightInfo &h = pci.hli;
  switch (h.status) {
    case 1:
      hli_ = h;
      forceActionConsumed_ = false;
      break;
    case 2:
      if (!hli_)
        hli_ = h;
      break;
    case 3:
      if (hli_) {
        size_t n = std::min(hli_->buttons.size(), h.buttons.size());
        for (size_t i = 0; i < n; ++i)
          hli_->buttons[i].command = h.buttons[i].command;
      } else {
        hli_ = h;
      }
      break;
    default:
      hli_ = h;
      break;
  }
  initialHighlightFromPci();
  if (hli_ && vm_.highlightedButton() != before) {
    Event e;
    e.kind = EventKind::HighlightChanged;
    e.highlightNumber = vm_.highlightedButton();
    queue_.push_back(e);
  }
}

void Engine::initialHighlightFromPci() {
  if (!hli_ || hli_->buttons.empty())
    return;
  if (highlightIndexForNumber(*hli_, vm_.highlightedButton()) >= 0)
    return;
  int resolved = 0;
  // Interpret fosl_btnn as an actual number when in range, else as an index.
  if (hli_->forceSelect >= hli_->startingButton &&
      hli_->forceSelect < hli_->startingButton + hli_->buttonCount)
    resolved = hli_->forceSelect;
  else if (hli_->forceSelect >= 1 && hli_->forceSelect <= hli_->buttonCount)
    resolved = hli_->startingButton + hli_->forceSelect - 1;
  else if (highlightIndexForNumber(*hli_, vm_.highlightedButton()) < 0 &&
           vm_.highlightedButton() > 0 &&
           vm_.highlightedButton() < hli_->startingButton + hli_->buttonCount)
    resolved = vm_.highlightedButton();
  if (resolved <= 0)
    resolved = hli_->buttons.front().number;
  vm_.setHighlightedButton(resolved);
}

namespace {

UserOp menuCallOp(int menuType) {
  switch (menuType) {
    case 2: return UserOp::TitleMenuCall;
    case 3: return UserOp::RootMenuCall;
    case 4: return UserOp::SubpictureMenuCall;
    case 5: return UserOp::AudioMenuCall;
    case 6: return UserOp::AngleMenuCall;
    default: return UserOp::ChapterMenuCall;
  }
}

} // namespace

std::optional<Pgc> Engine::menuPgcForCall(int menuType) const {
  if (menuType == 2)
    return disc_->vmgMenuPgc(2);
  if (menuType < 3 || menuType > 7)
    return std::nullopt;
  int v = vts_ > 0 ? vts_ : lastVts_;
  if (v <= 0)
    return std::nullopt;
  return disc_->vtsMenuPgc(v, menuType);
}

bool Engine::canMenuCall(int menuType) const {
  if (mode_ == Mode::Stopped && !hasPgc_)
    return false;
  if (isUserOpProhibited(menuCallOp(menuType)))
    return false;
  return menuPgcForCall(menuType).has_value();
}

bool Engine::menuCall(int menuType, bool honourProhibitions) {
  lastActionTransferred_ = false;
  if (honourProhibitions && isUserOpProhibited(menuCallOp(menuType)))
    return false;
  auto pgc = menuPgcForCall(menuType);
  if (!pgc)
    return false;
  if (isTitleDomain())
    saveResume(0);
  PendingEnter p;
  p.domain = menuType == 2 ? Domain::Vmgm : Domain::Vtsm;
  p.vts = menuType == 2 ? 0 : (vts_ > 0 ? vts_ : lastVts_);
  p.menuType = menuType;
  p.pgcn = pgc->number;
  p.runPre = true;
  pending_ = p;
  mode_ = Mode::NeedEnter;
  lastActionTransferred_ = true;
  return true;
}

bool Engine::menuCallTitle(bool honourProhibitions) { return menuCall(2, honourProhibitions); }

bool Engine::menuCallRoot(bool honourProhibitions) { return menuCall(3, honourProhibitions); }

bool Engine::canResume() const {
  return isMenuDomain() && resume_.valid && !isUserOpProhibited(UserOp::Resume);
}

bool Engine::resumeFromMenu() {
  lastActionTransferred_ = false;
  if (!canResume())
    return false;
  doResume(0);
  lastActionTransferred_ = true;
  return true;
}

bool Engine::canGoUp() const {
  if (!hasPgc_ || pgc_.goUpPgc == 0 || isUserOpProhibited(UserOp::GoUp))
    return false;
  // GoUp 0xFFFF is the engine's resume convention; see applyTransfer.
  return pgc_.goUpPgc != 0xFFFF || resume_.valid;
}

bool Engine::goUp() {
  lastActionTransferred_ = false;
  if (!canGoUp())
    return false;
  Transfer t;
  if (pgc_.goUpPgc == 0xFFFF) {
    t.kind = TransferKind::Resume;
    t.fromGoUp = true;
  } else {
    t.kind = TransferKind::SameDomainPgc;
    t.pgcn = pgc_.goUpPgc;
  }
  applyTransfer(t);
  lastActionTransferred_ = true;
  return true;
}

bool Engine::selectButtonNumber(int number) {
  lastActionTransferred_ = false;
  if (!isMenuDomain() || !hli_ || hli_->buttons.empty() ||
      isUserOpProhibited(UserOp::ButtonSelectOrActivate))
    return false;
  if (number < 1 || number > hli_->numericallySelectable)
    return false;
  int buttonNumber = hli_->startingButton + number - 1;
  int idx = highlightIndexForNumber(*hli_, buttonNumber);
  if (idx < 0)
    return false;
  vm_.setHighlightedButton(buttonNumber);
  return executeButtonCommand(hli_->buttons[size_t(idx)].command);
}

bool Engine::canPlayChapter(UserOp op) const {
  return isTitleDomain() && vts_ > 0 && !isUserOpProhibited(op);
}

bool Engine::playChapter(int ptt, UserOp op) {
  lastActionTransferred_ = false;
  if (!canPlayChapter(op))
    return false;
  int pgcn = 0, pgn = 0;
  if (!disc_->vtsPtt(vts_, vtsTtn_, ptt, pgcn, pgn))
    return false;
  lastActionTransferred_ = true;
  if (pgcn == pgcn_) {
    proceedToCell(entryCellForProgram(pgn));
    return true;
  }
  PendingEnter p;
  p.domain = Domain::Vtst;
  p.vts = vts_;
  p.pgcn = pgcn;
  p.program = pgn;
  p.runPre = true;
  p.globalTitle = globalTitle_;
  p.vtsTtn = vtsTtn_;
  pending_ = p;
  mode_ = Mode::NeedEnter;
  return true;
}

bool Engine::selectAudioPid(int pid) {
  if (!hasPgc_ || pid < 0 || isUserOpProhibited(UserOp::AudioStreamChange))
    return false;
  for (int n = 0; n < 8; ++n) {
    if (audioPidForStream(n) == pid) {
      vm_.sprm[1] = static_cast<uint16_t>(n);
      syncStreams();
      return true;
    }
  }
  return false;
}

bool Engine::selectSubtitlePid(int pid) {
  if (!hasPgc_ || isUserOpProhibited(UserOp::SubpictureStreamChange))
    return false;
  if (pid < 0) {
    vm_.sprm[2] = static_cast<uint16_t>(vm_.sprm[2] & ~0x40);
    syncStreams();
    return true;
  }
  for (int track = 0; track < 32; ++track) {
    int phys = subpictureTrackPhysical(track);
    if (phys >= 0 && 0x20 + phys == pid) {
      vm_.sprm[2] = static_cast<uint16_t>(0x40 | track);
      syncStreams();
      return true;
    }
  }
  return false;
}

bool Engine::selectAngle(int angle) {
  if (angle < 1 || angle > 9 || isUserOpProhibited(UserOp::AngleChange))
    return false;
  vm_.sprm[3] = static_cast<uint16_t>(angle);
  return true;
}

void Engine::updateTitleCellFromPosition() {
  // Follow the player through the title so SPRM 7 and the resume cell stay right after
  // seeks and as chapters pass.
  if (!isTitleDomain() || mode_ != Mode::TitlePaused || effectiveCells_.empty())
    return;
  uint64_t position = uint64_t(std::max(0.0, titlePositionSeconds_) * 90000.0);
  uint64_t start = 0;
  int pos = 0;
  for (int i = 0; i < int(effectiveCells_.size()); ++i) {
    int raw = effectiveCells_[size_t(i)];
    uint64_t length = (raw >= 1 && raw <= int(pgc_.cells.size()))
                          ? pgc_.cells[size_t(raw - 1)].duration90k : 0;
    pos = i;
    if (position < start + length)
      break;
    start += length;
  }
  if (pos == cellPos_)
    return;
  cellPos_ = pos;
  program_ = programForCell(effectiveCells_[size_t(cellPos_)]);
  vm_.sprm[7] = static_cast<uint16_t>(program_);
}

bool Engine::selectDirection(Direction dir) {
  lastActionTransferred_ = false;
  if (isUserOpProhibited(UserOp::ButtonSelectOrActivate))
    return false;
  if (!hli_ || hli_->buttons.empty())
    return false;
  int cur = vm_.highlightedButton();
  if (highlightIndexForNumber(*hli_, cur) < 0)
    cur = hli_->buttons.front().number;
  int next = buttonNumberInDirection(*hli_, cur, dir);
  if (next == cur)
    return false;
  vm_.setHighlightedButton(next);
  Event e;
  e.kind = EventKind::HighlightChanged;
  e.highlightNumber = next;
  queue_.push_back(e);
  return true;
}

bool Engine::executeButtonCommand(const NavCommand &command) {
  VmOutcome outcome = vm_.executeOne(command, context());
  syncNavTimer();
  handleOutcome(outcome);
  return true;
}

bool Engine::activateHighlighted() {
  lastActionTransferred_ = false;
  if (isUserOpProhibited(UserOp::ButtonSelectOrActivate))
    return false;
  if (!isMenuDomain() || !hli_ || hli_->buttons.empty())
    return false;
  int idx = highlightIndex();
  if (idx < 0)
    return false;
  return executeButtonCommand(hli_->buttons[size_t(idx)].command);
}

bool Engine::mouseSelect(int x, int y) {
  lastActionTransferred_ = false;
  if (isUserOpProhibited(UserOp::ButtonSelectOrActivate))
    return false;
  if (!hli_ || hli_->buttons.empty())
    return false;
  int number = buttonNumberAtPoint(*hli_, x, y);
  if (number == 0 || number == vm_.highlightedButton())
    return false;
  vm_.setHighlightedButton(number);
  Event e;
  e.kind = EventKind::HighlightChanged;
  e.highlightNumber = number;
  queue_.push_back(e);
  return true;
}

bool Engine::mouseActivate(int x, int y) {
  lastActionTransferred_ = false;
  if (isUserOpProhibited(UserOp::ButtonSelectOrActivate))
    return false;
  if (!hli_ || hli_->buttons.empty())
    return false;
  int number = buttonNumberAtPoint(*hli_, x, y);
  if (number == 0)
    return false;
  vm_.setHighlightedButton(number);
  int idx = highlightIndexForNumber(*hli_, number);
  if (idx < 0)
    return false;
  return executeButtonCommand(hli_->buttons[size_t(idx)].command);
}

int Engine::forceActionNumber() const {
  if (!hli_ || hli_->buttons.empty() || hli_->forceAction <= 0)
    return 0;
  int raw = hli_->forceAction;
  if (raw >= hli_->startingButton && raw < hli_->startingButton + hli_->buttonCount &&
      highlightIndexForNumber(*hli_, raw) >= 0)
    return raw;
  if (raw >= 1 && raw <= hli_->buttonCount)
    return hli_->buttons[size_t(raw - 1)].number;
  return 0;
}

double Engine::forceActionDelaySeconds() const {
  if (!hli_ || hli_->selectionEndPtm <= hli_->startPtm)
    return 0;
  double seconds = double(hli_->selectionEndPtm - hli_->startPtm) / 90000.0;
  return seconds <= 600.0 ? seconds : 0;
}

bool Engine::activateForceAction() {
  lastActionTransferred_ = false;
  int number = forceActionNumber();
  if (number == 0 || forceActionConsumed_)
    return false;
  forceActionConsumed_ = true;
  vm_.setHighlightedButton(number);
  int idx = highlightIndexForNumber(*hli_, number);
  if (idx < 0)
    return false;
  return executeButtonCommand(hli_->buttons[size_t(idx)].command);
}

void Engine::notifyTitleFinished() {
  if (isTitleDomain())
    titleFinishedPending_ = true;
}

void Engine::skipStill() {
  lastActionTransferred_ = true;
  if (mode_ == Mode::AtCellStill) {
    cellStillConsumed_ = true;
    mode_ = Mode::CellPlayback;
    if (const CellInfo *cell = currentCellInfo()) {
      sector_ = cell->lastSector + 1;
      atVobuStart_ = true;
      vobuRemaining_ = 0;
    }
    return;
  }
  if (mode_ == Mode::AtPgcStill) {
    pgcStillConsumed_ = true;
    runPostCommands();
    return;
  }
  if (mode_ == Mode::CellPlayback) {
    cellStillConsumed_ = true;
    if (const CellInfo *cell = currentCellInfo()) {
      sector_ = cell->lastSector + 1;
      atVobuStart_ = true;
      vobuRemaining_ = 0;
    }
  }
}

} // namespace vidcore::dvdmenu
