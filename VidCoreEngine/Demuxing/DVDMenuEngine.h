// Clean-room DVD menu shadow-VM engine: disc access, IFO lookup, and the domain/PGC/cell
// state machine driving DVDNavigation. Format and VM-command details come from published
// DVD-Video documentation; see docs/clean-room-dvd-navigation.md.
#pragma once

#import <Foundation/Foundation.h>

#import "DVDMenuDisc.h"
#import "DVDMenuFormat.h"
#import "DVDMenuVM.h"

#include <array>
#include <deque>
#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace vidcore::dvdmenu {

enum class Domain { FirstPlay, Vmgm, Vtsm, Vtst };

// User operation numbers (bit positions in PGC_UOP_CTL and VOBU_UOP_CTL).
enum class UserOp : int {
  ChapterPlay = 1,
  GoUp = 4,
  TimeOrChapterSearch = 5,
  PreviousChapterSearch = 6, // TopPG/PrevPG search.
  NextChapterSearch = 7,
  TitleMenuCall = 10,
  RootMenuCall = 11,
  SubpictureMenuCall = 12,
  AudioMenuCall = 13,
  AngleMenuCall = 14,
  ChapterMenuCall = 15,
  Resume = 16,
  ButtonSelectOrActivate = 17,
  AudioStreamChange = 20,
  SubpictureStreamChange = 21,
  AngleChange = 22,
};

enum class EventKind {
  Block,
  NavPacket,
  PgcEntered,
  CellEntered,
  TitleEntered,
  HighlightChanged,
  Still,
  Stopped,
  Failed,
};

struct Event {
  EventKind kind = EventKind::Stopped;
  std::array<uint8_t, 2048> block{}; // Block.
  PciPacket pci{};                   // NavPacket (this VOBU's raw PCI).
  DsiPacket dsi{};                   // NavPacket.
  Domain domain = Domain::FirstPlay; // PgcEntered.
  int vts = 0;
  int pgcn = 0;
  std::array<uint32_t, 16> clut{};
  VideoFormat videoFormat{};
  int globalTitle = 0; // TitleEntered.
  int vtsTitle = 0;
  int program = 0;
  int cell = 0;
  uint64_t elapsed90k = 0;
  bool isResume = false;   // TitleEntered: RSM back to a saved position.
  double stillSeconds = 0; // Still.
  bool infiniteStill = false;
  int highlightNumber = 0; // HighlightChanged.
  std::string message;     // Failed.
};

class Engine {
public:
  explicit Engine(std::unique_ptr<Disc> disc);
  ~Engine();

  Engine(const Engine &) = delete;
  Engine &operator=(const Engine &) = delete;

  // Queues the First Play entry transfer.
  void start();
  Event next();

  Disc &disc() { return *disc_; }
  Vm &vm() { return vm_; }
  Domain domain() const { return domain_; }
  bool isMenuDomain() const { return domain_ == Domain::Vmgm || domain_ == Domain::Vtsm; }
  bool isTitleDomain() const { return domain_ == Domain::Vtst; }
  int currentVts() const { return vts_; }
  int currentGlobalTitle() const { return globalTitle_; }
  int currentVtsTitle() const { return vtsTtn_; }
  int currentPgcNumber() const { return pgcn_; }
  int currentCell() const;
  int currentProgram() const { return program_; }
  const HighlightInfo *currentHighlight() const { return hli_ ? &*hli_ : nullptr; }
  const PciPacket *currentPci() const { return lastPci_ ? &*lastPci_ : nullptr; }
  const DsiPacket *currentDsi() const { return lastDsi_ ? &*lastDsi_ : nullptr; }
  int highlightNumber() const { return vm_.highlightedButton(); }
  int highlightIndex() const;
  int audioPid() const { return audioPid_; }
  int subtitlePid() const { return subtitlePid_; }
  int activeSubpictureStream() const { return activeSubp_; }
  // Finite cell still time (seconds) for the cell being played, else 0.
  int currentCellStillSeconds() const;

  // Menu calls honour the PGC and VOBU user-operation prohibitions unless
  // `honourProhibitions` is false (internal First Play skipping).
  bool menuCallTitle(bool honourProhibitions = true);
  bool menuCallRoot(bool honourProhibitions = true);
  bool isUserOpProhibited(UserOp op) const;
  // Menu call by menu type: 2 = VMGM title menu; 3..7 = VTSM root,
  // sub-picture, audio, angle and chapter menus.
  bool canMenuCall(int menuType) const;
  bool menuCall(int menuType, bool honourProhibitions = true);
  // RSM from a menu back to the title that called it.
  bool canResume() const;
  bool resumeFromMenu();
  // User Go Up: the current PGC's GoUp link.
  bool canGoUp() const;
  bool goUp();
  // Numeric button entry: selects and activates the nth numerically selectable button.
  bool selectButtonNumber(int number);
  // Chapter (PTT) search within the current title.
  bool canPlayChapter(UserOp op) const;
  bool playChapter(int ptt, UserOp op);
  // Record the viewer's stream choices in SPRM 1-3. -1 turns sub-pictures off.
  bool selectAudioPid(int pid);
  bool selectSubtitlePid(int pid);
  bool selectAngle(int angle);
  // Title playback position (seconds into the title), reported by the
  // player while in the title domain; used to resume at the exact point.
  void setTitlePosition(double seconds);
  // Force-action (foac_btnn): resolved button number (0 = none), delay from selection end
  // time, and whether it already fired for the current highlight group.
  int forceActionNumber() const;
  double forceActionDelaySeconds() const;
  bool forceActionConsumed() const { return forceActionConsumed_; }
  bool activateForceAction();
  bool selectDirection(Direction dir);
  bool activateHighlighted();
  bool mouseSelect(int x, int y);
  bool mouseActivate(int x, int y);
  bool lastActionTransferred() const { return lastActionTransferred_; }

  void notifyTitleFinished();
  void skipStill();
  bool pollNavTimer();

private:
  enum class Mode {
    NeedEnter,
    CellPlayback,
    TitlePaused,
    AtCellStill,
    AtPgcStill,
    Stopped,
    FailedMode,
  };

  struct PendingEnter {
    Domain domain = Domain::Vmgm;
    int vts = 0;
    int pgcn = 0;
    int cell = 0;    // Raw cell number, 0 = first cell.
    int program = 0; // Raw program number, 0 = none.
    bool runPre = true;
    bool isFirstPlay = false;
    int menuType = 0;
    int globalTitle = 0;
    int vtsTtn = 0;
    bool isResume = false;
    uint64_t resumePosition90k = 0;
  };

  struct ResumePoint {
    bool valid = false;
    Domain domain = Domain::Vtst;
    int vts = 0, globalTitle = 0, vtsTtn = 0, pgcn = 0, cell = 0, program = 0;
    int cellOverride = 0;
    uint64_t position90k = 0;      // Title playback position at the call.
    std::array<uint16_t, 9> sprm{}; // SPRM 0-8, restored by RSM.
  };

  std::unique_ptr<Disc> disc_;
  Vm vm_;
  Domain domain_ = Domain::FirstPlay;
  Mode mode_ = Mode::Stopped;
  int vts_ = 0;
  int globalTitle_ = 0;
  int vtsTtn_ = 0;
  int pgcn_ = 0;
  int lastVts_ = 0;
  Pgc pgc_;
  bool hasPgc_ = false;
  VideoFormat videoFormat_{};

  std::vector<int> effectiveCells_; // Raw cell numbers in playback order.
  std::vector<int> rawToEffective_; // Raw cell number -> effective index.
  int cellPos_ = 0;
  int program_ = 1;
  bool cellCommandRun_ = false;
  bool cellStillConsumed_ = false;
  bool postRun_ = false;
  bool pgcStillConsumed_ = false;

  uint32_t sector_ = 0;
  bool atVobuStart_ = true;
  uint32_t vobuRemaining_ = 0;

  std::optional<PciPacket> lastPci_;
  std::optional<DsiPacket> lastDsi_;
  std::optional<HighlightInfo> hli_;

  std::optional<PendingEnter> pending_;
  ResumePoint resume_;
  std::deque<Event> queue_;

  bool titleFinishedPending_ = false;
  bool forceActionConsumed_ = false;
  bool failed_ = false;
  bool lastActionTransferred_ = false;
  int audioPid_ = -1;
  int subtitlePid_ = -1;
  int activeSubp_ = -1;
  double navTimerDeadline_ = -1;
  uint32_t navTimerTracked_ = 0; // Last armed Vm::navTimerGeneration.
  double titlePositionSeconds_ = 0;

  // State machine steps. Each returns true when it may have queued work.
  bool machineStep();
  void enterPending();
  void enterPgc(const PendingEnter &pending);
  void proceedToCell(int rawCell);
  void endOfCell();
  void endOfPgc();
  void runPostCommands();
  bool handleOutcome(const VmOutcome &outcome);
  void applyTransfer(const Transfer &transfer);
  void doResume(int cellOverride);
  void saveResume(int cellOverride);
  void queueFallbackAfterPost();
  void fail(const std::string &message);
  void syncStreams();
  int audioPidForStream(int stream) const;
  std::optional<Pgc> menuPgcForCall(int menuType) const;
  int subpictureTrackPhysical(int track) const;
  void updateTitleCellFromPosition();
  void syncNavTimer();
  void updateNavTimerRegister();
  VmContext context() const;
  const CellInfo *currentCellInfo() const;
  int programForCell(int rawCell) const;
  int entryCellForProgram(int program) const;
  uint64_t elapsedBeforeCellPos() const;
  void applyHighlight(const PciPacket &pci);
  void ensureHighlightSelection();
  void initialHighlightFromPci();
  bool executeButtonCommand(const NavCommand &command);
};

} // namespace vidcore::dvdmenu
