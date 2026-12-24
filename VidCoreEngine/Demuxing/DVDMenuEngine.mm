// Clean-room DVD menu shadow-VM engine. See docs/clean-room-dvd-navigation.md.
#import "DVDMenuEngine.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace vidcore::dvdmenu {

// MARK: - Engine

constexpr uint32_t kSectorSize = 2048;

Engine::Engine(std::unique_ptr<Disc> disc) : disc_(std::move(disc)) {}
Engine::~Engine() = default;

void Engine::start() {
  PendingEnter pending;
  if (disc_->firstPlayPgc()) {
    pending.domain = Domain::FirstPlay;
    pending.isFirstPlay = true;
    pending.runPre = true;
  } else {
    pending.domain = Domain::Vmgm;
    pending.menuType = 2; // VMGM title-menu entry PGC.
    pending.runPre = true;
  }
  pending_ = pending;
  mode_ = Mode::NeedEnter;
}

Event Engine::next() {
  int guard = 0;
  while (queue_.empty() && guard++ < 512) {
    if (mode_ == Mode::FailedMode)
      break;
    if (!machineStep())
      break;
  }
  if (queue_.empty()) {
    Event e;
    e.kind = failed_ ? EventKind::Failed : EventKind::Stopped;
    queue_.push_back(e);
  }
  Event e = queue_.front();
  queue_.pop_front();
  return e;
}

VmContext Engine::context() const {
  VmContext ctx;
  ctx.pgc = hasPgc_ ? &pgc_ : nullptr;
  ctx.currentCell = currentCell();
  ctx.currentProgram = program_;
  return ctx;
}

int Engine::currentCell() const {
  if (effectiveCells_.empty())
    return 1;
  int pos = std::max(0, std::min(cellPos_, int(effectiveCells_.size()) - 1));
  return effectiveCells_[size_t(pos)];
}

const CellInfo *Engine::currentCellInfo() const {
  if (!hasPgc_ || effectiveCells_.empty())
    return nullptr;
  int raw = currentCell();
  if (raw < 1 || raw > int(pgc_.cells.size()))
    return nullptr;
  return &pgc_.cells[size_t(raw - 1)];
}

int Engine::currentCellStillSeconds() const {
  const CellInfo *cell = currentCellInfo();
  if (!cell || cellStillConsumed_ || cell->stillTime == 0 || cell->stillTime >= 255)
    return 0;
  return cell->stillTime;
}

int Engine::programForCell(int rawCell) const {
  int program = 1;
  for (size_t i = 0; i < pgc_.programMap.size(); ++i)
    if (pgc_.programMap[i] <= rawCell)
      program = int(i + 1);
  return program;
}

int Engine::entryCellForProgram(int program) const {
  if (program >= 1 && program <= int(pgc_.programMap.size()))
    return pgc_.programMap[size_t(program - 1)];
  return 1;
}

uint64_t Engine::elapsedBeforeCellPos() const {
  uint64_t total = 0;
  for (int i = 0; i < cellPos_ && i < int(effectiveCells_.size()); ++i) {
    int raw = effectiveCells_[size_t(i)];
    if (raw >= 1 && raw <= int(pgc_.cells.size()))
      total += pgc_.cells[size_t(raw - 1)].duration90k;
  }
  return total;
}

int Engine::highlightIndex() const {
  if (!hli_)
    return -1;
  return highlightIndexForNumber(*hli_, vm_.highlightedButton());
}

bool Engine::machineStep() {
  if (failed_)
    return false;
  switch (mode_) {
    case Mode::NeedEnter:
      enterPending();
      return true;
    case Mode::CellPlayback:
      // One sector (or one cell/PGC transition) per step.
      if (atVobuStart_) {
        const CellInfo *cell = currentCellInfo();
        if (!cell || sector_ > cell->lastSector) {
          endOfCell();
          return true;
        }
        uint8_t buf[kSectorSize];
        int menuVts = domain_ == Domain::Vmgm ? 0 : vts_;
        if (!disc_->readMenuSector(menuVts, sector_, buf)) {
          fail("Could not read the DVD menu data.");
          return true;
        }
        PciPacket pci;
        DsiPacket dsi;
        if (!parsePciPacket(buf, kSectorSize, pci) ||
            !parseDsiPacket(buf, kSectorSize, dsi)) {
          fail("Invalid navigation pack in the DVD menu.");
          return true;
        }
        lastPci_ = pci;
        lastDsi_ = dsi;
        applyHighlight(pci);
        Event e;
        e.kind = EventKind::NavPacket;
        e.pci = pci;
        e.dsi = dsi;
        queue_.push_back(e);
        vobuRemaining_ = std::min(dsi.vobuEa, cell->lastSector - sector_);
        ++sector_;
        atVobuStart_ = vobuRemaining_ == 0;
        return true;
      }
      if (vobuRemaining_ > 0) {
        uint8_t buf[kSectorSize];
        int menuVts = domain_ == Domain::Vmgm ? 0 : vts_;
        if (!disc_->readMenuSector(menuVts, sector_, buf)) {
          fail("Could not read the DVD menu data.");
          return true;
        }
        Event e;
        e.kind = EventKind::Block;
        memcpy(e.block.data(), buf, kSectorSize);
        queue_.push_back(e);
        --vobuRemaining_;
        ++sector_;
        if (vobuRemaining_ == 0)
          atVobuStart_ = true;
        return true;
      }
      atVobuStart_ = true;
      return true;
    case Mode::TitlePaused:
      if (titleFinishedPending_) {
        titleFinishedPending_ = false;
        runPostCommands();
        return true;
      }
      {
        Event e;
        e.kind = EventKind::Stopped;
        queue_.push_back(e);
      }
      return true;
    case Mode::AtCellStill:
    case Mode::AtPgcStill:
    case Mode::Stopped: {
      Event e;
      e.kind = EventKind::Stopped;
      queue_.push_back(e);
      return true;
    }
    case Mode::FailedMode:
      return false;
  }
  return false;
}

void Engine::enterPending() {
  PendingEnter pending = *pending_;
  pending_.reset();
  enterPgc(pending);
}

void Engine::enterPgc(const PendingEnter &pending) {
  std::optional<Pgc> pgc;
  Domain dom = pending.domain;
  if (pending.isFirstPlay) {
    pgc = disc_->firstPlayPgc();
    if (!pgc) {
      PendingEnter fallback;
      fallback.domain = Domain::Vmgm;
      fallback.menuType = 2;
      pending_ = fallback;
      mode_ = Mode::NeedEnter;
      return;
    }
  } else if (dom == Domain::Vmgm) {
    pgc = pending.pgcn > 0 ? disc_->vmgPgc(pending.pgcn)
                           : disc_->vmgMenuPgc(pending.menuType ? pending.menuType : 2);
    if (!pgc) {
      fail("The Video Manager menu PGC was not found on this disc.");
      return;
    }
  } else if (dom == Domain::Vtsm) {
    pgc = pending.pgcn > 0 ? disc_->vtsMenuPgcByNumber(pending.vts, pending.pgcn)
                           : disc_->vtsMenuPgc(pending.vts, pending.menuType);
    if (!pgc) {
      fail("The titleset menu PGC was not found on this disc.");
      return;
    }
  } else if (dom == Domain::Vtst) {
    pgc = pending.pgcn > 0 ? disc_->vtsPgc(pending.vts, pending.pgcn)
                           : disc_->vtsTitleEntryPgc(pending.vts, pending.vtsTtn);
    if (!pgc) {
      fail("The title PGC was not found on this disc.");
      return;
    }
  } else {
    fail("Invalid DVD domain transition.");
    return;
  }

  domain_ = dom;
  vts_ = (dom == Domain::Vmgm || dom == Domain::FirstPlay) ? 0 : pending.vts;
  pgcn_ = pgc->number;
  if (dom == Domain::Vtst) {
    if (pending.globalTitle > 0)
      globalTitle_ = pending.globalTitle;
    if (pending.vtsTtn > 0)
      vtsTtn_ = pending.vtsTtn;
    vm_.sprm[4] = static_cast<uint16_t>(globalTitle_);
    vm_.sprm[5] = static_cast<uint16_t>(vtsTtn_);
  }
  if (vts_ > 0)
    lastVts_ = vts_;
  hasPgc_ = true;
  pgc_ = *pgc;
  videoFormat_ = dom == Domain::Vtst ? disc_->titleVideoFormat(vts_)
                                     : disc_->menuVideoFormat(vts_);
  if (pgcn_ > 0)
    vm_.sprm[6] = static_cast<uint16_t>(pgcn_);

  // Effective playback cell order, resolving angle blocks by SPRM 3.
  effectiveCells_.clear();
  rawToEffective_.assign(pgc_.cells.size() + 1, -1);
  int angle = std::max(1, std::min<int>(vm_.sprm[3], 9));
  for (size_t i = 0; i < pgc_.cells.size();) {
    uint8_t flags = pgc_.cells[i].category0;
    int blockType = (flags >> 4) & 0x03;
    int blockMode = (flags >> 6) & 0x03;
    if (blockType == 1 && blockMode == 1) {
      size_t end = i;
      while (end + 1 < pgc_.cells.size()) {
        int nextMode = (pgc_.cells[end + 1].category0 >> 6) & 0x03;
        if (nextMode != 2 && nextMode != 3)
          break;
        ++end;
        if (nextMode == 3)
          break;
      }
      size_t pick = i + std::min<size_t>(size_t(angle - 1), end - i);
      int eff = int(effectiveCells_.size());
      effectiveCells_.push_back(int(pick + 1));
      for (size_t k = i; k <= end; ++k)
        rawToEffective_[k + 1] = eff;
      i = end + 1;
    } else {
      rawToEffective_[i + 1] = int(effectiveCells_.size());
      effectiveCells_.push_back(int(i + 1));
      ++i;
    }
  }
  cellPos_ = 0;
  program_ = 1;
  cellCommandRun_ = false;
  cellStillConsumed_ = false;
  postRun_ = false;
  pgcStillConsumed_ = false;
  hli_.reset();
  lastPci_.reset();
  lastDsi_.reset();
  syncStreams();

  Event e;
  e.kind = EventKind::PgcEntered;
  e.domain = domain_;
  e.vts = vts_;
  e.pgcn = pgcn_;
  e.clut = pgc_.clut;
  e.videoFormat = videoFormat_;
  queue_.push_back(e);

  if (pending.isFirstPlay) {
    VmOutcome outcome = vm_.executeList(pgc_.preCommands, context());
    if (outcome.ok && !outcome.hasTransfer && pgc_.preCommands.empty())
      outcome = vm_.executeList(pgc_.postCommands, context());
    syncNavTimer();
    if (handleOutcome(outcome))
      return;
    if (failed_)
      return;
    // First Play that does not transfer: use the VMGM title menu.
    PendingEnter fallback;
    fallback.domain = Domain::Vmgm;
    fallback.menuType = 2;
    pending_ = fallback;
    mode_ = Mode::NeedEnter;
    return;
  }

  if (pending.runPre) {
    VmOutcome outcome = vm_.executeList(pgc_.preCommands, context());
    syncNavTimer();
    if (handleOutcome(outcome))
      return;
    if (failed_)
      return;
  }

  int rawCell = 1;
  if (pending.cell > 0)
    rawCell = pending.cell;
  else if (pending.program > 0)
    rawCell = entryCellForProgram(pending.program);
  else if (!effectiveCells_.empty())
    rawCell = effectiveCells_[0];
  proceedToCell(rawCell);
  if (pending.isResume && !queue_.empty() && queue_.back().kind == EventKind::TitleEntered) {
    queue_.back().isResume = true;
    if (pending.cell <= 0) {
      queue_.back().elapsed90k = pending.resumePosition90k;
      titlePositionSeconds_ = double(pending.resumePosition90k) / 90000.0;
      updateTitleCellFromPosition();
    }
  }
}

void Engine::proceedToCell(int rawCell) {
  if (effectiveCells_.empty()) {
    runPostCommands();
    return;
  }
  int eff = -1;
  if (rawCell >= 1 && rawCell < int(rawToEffective_.size()))
    eff = rawToEffective_[size_t(rawCell)];
  if (eff < 0) {
    runPostCommands();
    return;
  }
  cellPos_ = eff;
  cellCommandRun_ = false;
  cellStillConsumed_ = false;
  int raw = effectiveCells_[size_t(cellPos_)];
  program_ = programForCell(raw);
  vm_.sprm[7] = static_cast<uint16_t>(program_);

  if (domain_ == Domain::Vtst) {
    Event e;
    e.kind = EventKind::TitleEntered;
    e.globalTitle = globalTitle_;
    e.vtsTitle = vtsTtn_;
    e.program = program_;
    e.cell = raw;
    e.elapsed90k = elapsedBeforeCellPos();
    titlePositionSeconds_ = double(e.elapsed90k) / 90000.0;
    queue_.push_back(e);
    mode_ = Mode::TitlePaused;
    return;
  }

  const CellInfo &cell = pgc_.cells[size_t(raw - 1)];
  sector_ = cell.firstSector;
  atVobuStart_ = true;
  vobuRemaining_ = 0;
  hli_.reset();
  forceActionConsumed_ = false;
  Event e;
  e.kind = EventKind::CellEntered;
  e.cell = raw;
  queue_.push_back(e);
  mode_ = Mode::CellPlayback;
}

void Engine::endOfCell() {
  const CellInfo *cell = currentCellInfo();
  if (!cell) {
    endOfPgc();
    return;
  }
  if (!cellCommandRun_ && cell->commandNumber > 0 &&
      cell->commandNumber <= int(pgc_.cellCommands.size())) {
    cellCommandRun_ = true;
    VmOutcome outcome =
        vm_.executeOne(pgc_.cellCommands[size_t(cell->commandNumber - 1)], context());
    syncNavTimer();
    if (handleOutcome(outcome))
      return;
    if (failed_)
      return;
  }
  if (!cellStillConsumed_ && cell->stillTime > 0) {
    cellStillConsumed_ = true;
    Event e;
    e.kind = EventKind::Still;
    e.infiniteStill = cell->stillTime == 255; // Held until the viewer acts.
    e.stillSeconds = e.infiniteStill ? 0 : cell->stillTime;
    queue_.push_back(e);
    mode_ = Mode::AtCellStill;
    return;
  }
  if (cellPos_ + 1 < int(effectiveCells_.size())) {
    ++cellPos_;
    cellCommandRun_ = false;
    cellStillConsumed_ = false;
    int raw = effectiveCells_[size_t(cellPos_)];
    program_ = programForCell(raw);
    vm_.sprm[7] = static_cast<uint16_t>(program_);
    sector_ = pgc_.cells[size_t(raw - 1)].firstSector;
    atVobuStart_ = true;
    vobuRemaining_ = 0;
    hli_.reset();
    Event e;
    e.kind = EventKind::CellEntered;
    e.cell = raw;
    queue_.push_back(e);
    mode_ = Mode::CellPlayback;
    return;
  }
  endOfPgc();
}

void Engine::endOfPgc() {
  if (!postRun_) {
    if (!pgcStillConsumed_ && pgc_.stillTime > 0) {
      pgcStillConsumed_ = true;
      Event e;
      e.kind = EventKind::Still;
      e.infiniteStill = pgc_.stillTime == 255;
      e.stillSeconds = e.infiniteStill ? 0 : pgc_.stillTime;
      queue_.push_back(e);
      mode_ = Mode::AtPgcStill;
      return;
    }
    runPostCommands();
    return;
  }
  queueFallbackAfterPost();
}

void Engine::runPostCommands() {
  if (postRun_) {
    queueFallbackAfterPost();
    return;
  }
  postRun_ = true;
  VmOutcome outcome = vm_.executeList(pgc_.postCommands, context());
  syncNavTimer();
  if (handleOutcome(outcome))
    return;
  if (failed_)
    return;
  queueFallbackAfterPost();
}

void Engine::queueFallbackAfterPost() {
  if (pgc_.nextPgc > 0 && pgc_.nextPgc != pgcn_) {
    PendingEnter p;
    p.domain = domain_;
    p.vts = vts_;
    p.pgcn = pgc_.nextPgc;
    p.runPre = true;
    p.globalTitle = globalTitle_;
    p.vtsTtn = vtsTtn_;
    pending_ = p;
    mode_ = Mode::NeedEnter;
    return;
  }
  if (isMenuDomain()) {
    Event s;
    s.kind = EventKind::Still;
    s.infiniteStill = true;
    queue_.push_back(s);
  }
  Event e;
  e.kind = EventKind::Stopped;
  queue_.push_back(e);
  mode_ = Mode::Stopped;
}

void Engine::fail(const std::string &message) {
  if (failed_)
    return;
  failed_ = true;
  mode_ = Mode::FailedMode;
  Event e;
  e.kind = EventKind::Failed;
  e.message = message;
  queue_.push_back(e);
}

bool Engine::handleOutcome(const VmOutcome &outcome) {
  if (!outcome.ok) {
    lastActionTransferred_ = true;
    fail(outcome.error.empty() ? std::string("DVD navigation failed.") : outcome.error);
    return true;
  }
  syncStreams();
  if (!outcome.hasTransfer)
    return false;
  lastActionTransferred_ = true;
  applyTransfer(outcome.transfer);
  return true;
}

}
