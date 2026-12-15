// Clean-room VM interpreter. See docs/clean-room-dvd-navigation.md.
#import "DVDMenuVM.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <random>

namespace vidcore::dvdmenu {

// MARK: - VM interpreter

namespace {

bool validRegisterCode(uint8_t code) {
  return code <= 0x0F || (code >= 0x80 && code <= 0x97);
}

} // namespace

Vm::Vm() {
  // SPRM defaults from the published SPRM table.
  sprm[1] = 15;      // ASTN: none.
  sprm[2] = 62;      // SPSTN: none.
  sprm[3] = 1;       // AGLN.
  sprm[4] = 1;       // TTN.
  sprm[5] = 1;       // VTS_TTN.
  sprm[7] = 1;       // PTTN.
  sprm[8] = 1024;    // HL_BTNN: button 1.
  sprm[16] = 0xFFFF; // Preferred audio language.
  sprm[18] = 0xFFFF; // Preferred sub-picture language.
  nowSeconds = [] {
    using namespace std::chrono;
    return duration<double>(steady_clock::now().time_since_epoch()).count();
  };
  std::random_device rd;
  rngState = ((uint64_t(rd()) << 32) | rd()) ^ uint64_t(std::chrono::steady_clock::now()
                                                           .time_since_epoch()
                                                           .count());
}

double Vm::now() const {
  return nowSeconds ? nowSeconds() : 0.0;
}

uint16_t Vm::gprmValue(int index) const {
  uint16_t base = counterMode[index] ? counterBase[index] : gprm[index];
  if (!counterMode[index])
    return base;
  double elapsed = now() - counterStart[index];
  if (elapsed < 0)
    elapsed = 0;
  return static_cast<uint16_t>((uint32_t(base) + uint64_t(elapsed)) & 0xFFFF);
}

void Vm::setGprm(int index, uint16_t value) {
  if (counterMode[index]) {
    counterBase[index] = value;
    counterStart[index] = now();
  } else {
    gprm[index] = value;
  }
}

bool Vm::readRegister(uint8_t code, uint16_t &value) const {
  if (code <= 0x0F) {
    value = gprmValue(code);
    return true;
  }
  if (code >= 0x80 && code <= 0x97) {
    value = sprm[code - 0x80];
    return true;
  }
  return false;
}

uint16_t Vm::readRegOrThrow(uint8_t code) {
  uint16_t value = 0;
  if (!readRegister(code, value))
    throw Failure{"Invalid register code in DVD command."};
  return value;
}

void Vm::setHighlightedButton(int number) {
  sprm[8] = static_cast<uint16_t>((number & 0x3F) << 10);
}

uint16_t Vm::randomUpTo(uint16_t maxValue) {
  if (maxValue == 0)
    throw Failure{"Random DVD command has a zero range."};
  // xorshift64*; the exact value is unspecified by the format.
  rngState ^= rngState >> 12;
  rngState ^= rngState << 25;
  rngState ^= rngState >> 27;
  uint64_t r = rngState * 0x2545F4914F6CDD1DULL;
  return static_cast<uint16_t>(1 + (r % maxValue));
}

bool Vm::evaluateCompare(int cmpOp, uint16_t lhs, uint16_t rhs) {
  switch (cmpOp) {
    case 0: return true;
    case 1: return (lhs & rhs) != 0;
    case 2: return lhs == rhs;
    case 3: return lhs != rhs;
    case 4: return lhs >= rhs;
    case 5: return lhs > rhs;
    case 6: return lhs <= rhs;
    case 7: return lhs < rhs;
    default: throw Failure{"Invalid compare operation in DVD command."};
  }
}

void Vm::applySetOperation(int dest, int op, uint16_t srcValue, uint8_t srcRegisterCode,
                           bool srcIsRegister) {
  if (dest < 0 || dest > 15)
    throw Failure{"Invalid destination register in DVD command."};
  if (srcIsRegister && !validRegisterCode(srcRegisterCode))
    throw Failure{"Invalid source register in DVD command."};
  // Authoring guidelines only use SPRM sources with mov/and/or/xor, but the value is well
  // defined for every operation; accept it rather than failing the list on a non-conforming disc.

  uint16_t cur = gprmValue(dest);
  uint16_t result = cur;
  switch (op) {
    case 0: return;
    case 1: result = srcValue; break;
    case 2: {
      if (!srcIsRegister || srcRegisterCode > 0x0F)
        throw Failure{"Swap requires a GPRM source."};
      uint16_t other = gprmValue(srcRegisterCode);
      setGprm(srcRegisterCode, cur);
      result = other;
      break;
    }
    // Arithmetic saturates rather than wraps; division/modulo by zero yield 0xFFFF
    // instead of aborting the list.
    case 3: result = static_cast<uint16_t>(std::min<uint32_t>(uint32_t(cur) + srcValue, 0xFFFF)); break;
    case 4: result = cur > srcValue ? static_cast<uint16_t>(cur - srcValue) : 0; break;
    case 5: result = static_cast<uint16_t>(std::min<uint32_t>(uint32_t(cur) * srcValue, 0xFFFF)); break;
    case 6: result = srcValue == 0 ? 0xFFFF : static_cast<uint16_t>(cur / srcValue); break;
    case 7: result = srcValue == 0 ? 0xFFFF : static_cast<uint16_t>(cur % srcValue); break;
    case 8: result = srcValue == 0 ? 0 : randomUpTo(srcValue); break;
    case 9: result = static_cast<uint16_t>(cur & srcValue); break;
    case 10: result = static_cast<uint16_t>(cur | srcValue); break;
    case 11: result = static_cast<uint16_t>(cur ^ srcValue); break;
    default: throw Failure{"Invalid set operation in DVD command."};
  }
  setGprm(dest, result);
}

Transfer Vm::linkTransfer(int linkKind, int byte6, int byte7, const VmContext &ctx,
                          bool &hasTransfer) {
  Transfer t;
  hasTransfer = true;
  auto hlFromByte = [&](int hlByte) {
    int hl = (hlByte >> 2) & 0x3F;
    if (hl > 0) {
      setHighlightedButton(hl);
      t.hlButton = hl;
    }
  };
  auto entryCellForProgram = [&](int program) -> int {
    if (!ctx.pgc || program < 1 || program > int(ctx.pgc->programMap.size()))
      throw Failure{"Program number out of range in DVD link command."};
    return ctx.pgc->programMap[size_t(program - 1)];
  };

  if (linkKind == 1) {
    hlFromByte(byte6);
    switch (byte7 & 0x1F) {
      case 0: hasTransfer = false; return t;
      case 1: t.kind = TransferKind::SameDomainCell; t.cell = ctx.currentCell; return t;
      case 2: t.kind = TransferKind::SameDomainCell; t.cell = ctx.currentCell + 1; return t;
      case 3: t.kind = TransferKind::SameDomainCell; t.cell = std::max(1, ctx.currentCell - 1); return t;
      case 5: t.kind = TransferKind::SameDomainProgram; t.program = ctx.currentProgram;
              t.cell = entryCellForProgram(ctx.currentProgram); return t;
      case 6:
        if (ctx.pgc && ctx.currentProgram >= int(ctx.pgc->programMap.size())) {
          t.kind = TransferKind::TailPgc;
          return t;
        }
        t.kind = TransferKind::SameDomainProgram; t.program = ctx.currentProgram + 1;
        t.cell = entryCellForProgram(t.program); return t;
      case 7: t.kind = TransferKind::SameDomainProgram;
              t.program = std::max(1, ctx.currentProgram - 1);
              t.cell = entryCellForProgram(t.program); return t;
      case 9: t.kind = TransferKind::SameDomainPgc;
              t.pgcn = ctx.pgc ? ctx.pgc->number : 0; return t;
      case 10: t.kind = TransferKind::SameDomainPgc;
               t.pgcn = ctx.pgc ? ctx.pgc->nextPgc : 0;
               if (t.pgcn == 0) throw Failure{"LinkNextPGC has no next PGC."};
               return t;
      case 11: t.kind = TransferKind::SameDomainPgc;
               t.pgcn = ctx.pgc ? ctx.pgc->prevPgc : 0;
               if (t.pgcn == 0) throw Failure{"LinkPrevPGC has no previous PGC."};
               return t;
      case 12:
        if (ctx.pgc && ctx.pgc->goUpPgc == 0xFFFF) {
          // Engine convention (not in the format): resume when a resume point exists;
          // fail visibly otherwise.
          t.kind = TransferKind::Resume;
          t.fromGoUp = true;
          return t;
        }
        t.kind = TransferKind::SameDomainPgc;
        t.pgcn = ctx.pgc ? ctx.pgc->goUpPgc : 0;
        if (t.pgcn == 0) throw Failure{"LinkGoUpPGC has no go-up PGC."};
        return t;
      case 13: t.kind = TransferKind::TailPgc; return t;
      case 16: t.kind = TransferKind::Resume; return t;
      default: throw Failure{"Invalid link-subset code in DVD command."};
    }
  }
  switch (linkKind) {
    case 4:
      t.kind = TransferKind::SameDomainPgc;
      t.pgcn = ((byte6 & 0x7F) << 8) | byte7;
      if (t.pgcn == 0)
        throw Failure{"LinkPGCN with PGC number zero."};
      return t;
    case 5:
      hlFromByte(byte6);
      t.kind = TransferKind::LinkPttn;
      t.ptt = ((byte6 & 0x03) << 8) | byte7;
      if (t.ptt == 0)
        throw Failure{"LinkPTTN with PTT number zero."};
      return t;
    case 6:
      hlFromByte(byte6);
      t.kind = TransferKind::SameDomainProgram;
      t.program = byte7 & 0x7F;
      t.cell = entryCellForProgram(t.program);
      return t;
    case 7:
      hlFromByte(byte6);
      t.kind = TransferKind::SameDomainCell;
      t.cell = byte7;
      return t;
    default:
      throw Failure{"Invalid link kind in DVD command."};
  }
}

VmOutcome Vm::executeList(const std::vector<NavCommand> &commands, const VmContext &ctx) {
  VmOutcome outcome;
  try {
    size_t pc = 0;
    size_t steps = 0;
    while (pc < commands.size()) {
      if (++steps > 1024)
        throw Failure{"DVD command list did not terminate."};
      const uint8_t *b = commands[pc].bytes.data();
      uint8_t b0 = b[0], b1 = b[1];
      int type = b0 >> 5;
      int cmpOp = (b1 >> 4) & 0x07;
      bool cmpIsConst = (b1 & 0x80) != 0;
      auto compareFormat1 = [&]() -> bool {
        // Bytes 3 (left reg) and 5 (right reg) or 4-5 (constant).
        if (cmpOp == 0)
          return true;
        uint16_t lhs = readRegOrThrow(b[3]);
        uint16_t rhs = cmpIsConst ? read16BE(b + 4) : readRegOrThrow(b[5]);
        return evaluateCompare(cmpOp, lhs, rhs);
      };
      auto compareFormat2 = [&]() -> bool {
        // Bytes 6-7 are the two compare registers (Jump/Call/SetSystem).
        if (cmpOp == 0)
          return true;
        if (cmpIsConst)
          throw Failure{"Constant compare not defined for this DVD command."};
        return evaluateCompare(cmpOp, readRegOrThrow(b[6]), readRegOrThrow(b[7]));
      };

      ++pc; // Default advance; Goto/Break/transfer override below.

      if (type == 0) {
        int code = b1 & 0x0F;
        if ((b0 & 0x1F) != 0)
          throw Failure{"Invalid DVD command."};
        switch (code) {
          case 0: break; // NOP.
          case 1: // Goto line (1-based within this list).
            if (b[7] == 0)
              throw Failure{"Goto with line zero."};
            if (compareFormat1())
              pc = size_t(b[7] - 1);
            break;
          case 2: // Break.
            if (compareFormat1())
              return outcome;
            break;
          case 3: // SetTmpPML: tolerant, no password UI in the shadow VM.
            if (compareFormat1()) {
              sprm[13] = static_cast<uint16_t>(b[6] & 0x0F);
              if (b[7] > 0)
                pc = size_t(b[7] - 1);
            }
            break;
          default: throw Failure{"Unsupported DVD command."};
        }
        continue;
      }

      if (type == 1) {
        bool direct = (b0 & 0x10) != 0;
        int code = b1 & 0x0F;
        if (!direct) {
          // Link family.
          switch (code) {
            case 0: break; // NOP.
            case 1: case 4: case 5: case 6: case 7: {
              if (compareFormat1()) {
                bool has = false;
                Transfer t = linkTransfer(code, b[6], b[7], ctx, has);
                if (has) {
                  outcome.hasTransfer = true;
                  outcome.transfer = t;
                  return outcome;
                }
              }
              break;
            }
            default: throw Failure{"Unsupported DVD link command."};
          }
        } else {
          switch (code) {
            case 0: break; // NOP.
            case 1: // Exit.
              if (compareFormat2()) {
                outcome.hasTransfer = true;
                outcome.transfer.kind = TransferKind::Exit;
                return outcome;
              }
              break;
            case 2:
            case 3:
            case 5: {
              if (compareFormat2()) {
                Transfer t;
                t.kind = code == 2 ? TransferKind::JumpTitle
                         : code == 3 ? TransferKind::JumpVtsTitle
                                     : TransferKind::JumpVtsPtt;
                t.titleNumber = b[5] & 0x7F;
                if (code == 5)
                  t.ptt = read16BE(b + 2) & 0x03FF;
                outcome.hasTransfer = true;
                outcome.transfer = t;
                return outcome;
              }
              break;
            }
            case 6:
            case 8: {
              if (compareFormat2()) {
                Transfer t;
                bool call = code == 8;
                int selector = b[5] >> 6;
                int lowNibble = b[5] & 0x0F;
                switch (selector) {
                  case 0: // Reserved bits are ignored.
                    t.kind = call ? TransferKind::CallSsFp : TransferKind::JumpSsFp;
                    t.rsmCell = call ? b[4] : 0;
                    break;
                  case 1:
                    t.kind = call ? TransferKind::CallSsVmgmMenu : TransferKind::JumpSsVmgmMenu;
                    t.menuType = lowNibble;
                    t.rsmCell = call ? b[4] : 0;
                    break;
                  case 2:
                    t.kind = call ? TransferKind::CallSsVtsm : TransferKind::JumpSsVtsm;
                    t.menuType = lowNibble;
                    if (call) {
                      t.rsmCell = b[4];
                    } else {
                      t.vtsTitleNumber = b[3];
                      t.vts = b[4];
                    }
                    break;
                  default:
                    t.kind = call ? TransferKind::CallSsVmgmPgc : TransferKind::JumpSsVmgmPgc;
                    t.pgcn = read16BE(b + 2) & 0x7FFF;
                    t.rsmCell = call ? b[4] : 0;
                    break;
                }
                outcome.hasTransfer = true;
                outcome.transfer = t;
                return outcome;
              }
              break;
            }
            default: throw Failure{"Unsupported DVD jump command."};
          }
        }
        continue;
      }

      if (type == 2) {
        // SetSystem: bit4 = direct, low nibble = subcommand.
        bool direct = (b0 & 0x10) != 0;
        int sub = b0 & 0x0F;
        int linkKind = b1 & 0x0F;
        if (sub == 0) {
          if (linkKind == 0)
            continue; // NOP.
          throw Failure{"Invalid SetSystem command."};
        }
        if (sub != 1 && sub != 2 && sub != 3 && sub != 4 && sub != 6)
          throw Failure{"Unsupported SetSystem command."};

        if (linkKind == 0) {
          if (!compareFormat2())
            continue;
        } else if (cmpOp != 0 || cmpIsConst) {
          throw Failure{"SetSystem command combines compare and link."};
        }

        switch (sub) {
          case 1: { // SetSTN
            auto streamValue = [&](uint8_t field) -> uint16_t {
              if (direct)
                return field & 0x7F;
              uint8_t reg = field & 0x7F;
              if (reg > 0x0F)
                throw Failure{"SetSTN indirect register out of range."};
              return gprmValue(reg);
            };
            if (b[3] & 0x80) sprm[1] = streamValue(b[3]);
            if (b[4] & 0x80) sprm[2] = streamValue(b[4]);
            if (b[5] & 0x80) sprm[3] = streamValue(b[5]);
            break;
          }
          case 2: { // SetNVTMR
            uint16_t timer = direct ? read16BE(b + 2) : gprmValue(b[3] & 0x0F);
            sprm[9] = timer;
            sprm[10] = read16BE(b + 4) & 0x7FFF;
            ++navTimerGeneration;
            break;
          }
          case 3: { // SetGPRMMD
            uint16_t value = direct ? read16BE(b + 2) : gprmValue(b[3] & 0x0F);
            int dest = b[5] & 0x0F;
            counterMode[dest] = (b[5] & 0x80) != 0;
            counterBase[dest] = value;
            counterStart[dest] = now();
            gprm[dest] = value;
            break;
          }
          case 4: // SetAMXMD
            sprm[11] = direct ? read16BE(b + 4) : gprmValue(b[5] & 0x0F);
            break;
          case 6: { // SetHL_BTNN: bits 15-10 only; button 0 leaves it unchanged.
            uint16_t value = static_cast<uint16_t>(
                (direct ? read16BE(b + 4) : gprmValue(b[5] & 0x0F)) & 0xFC00);
            if (value != 0)
              sprm[8] = value;
            break;
          }
        }
        if (linkKind != 0) {
          bool has = false;
          Transfer t = linkTransfer(linkKind, b[6], b[7], ctx, has);
          if (has) {
            outcome.hasTransfer = true;
            outcome.transfer = t;
            return outcome;
          }
        }
        continue;
      }

      if (type == 3) {
        // Plain Set: bit4 = direct, low nibble = set op.
        bool direct = (b0 & 0x10) != 0;
        int setOp = b0 & 0x0F;
        int cmdField = b1 & 0x0F;
        if (setOp == 0 && cmdField == 0)
          continue; // NOP.
        if (setOp < 1 || setOp > 11)
          throw Failure{"Invalid set operation in DVD command."};
        int dest = b[3];
        bool doSet = true;
        if (cmdField == 0) {
          if (cmpOp != 0) {
            uint16_t lhs = readRegOrThrow(b[2]);
            uint16_t rhs = cmpIsConst ? read16BE(b + 6) : readRegOrThrow(b[7]);
            doSet = evaluateCompare(cmpOp, lhs, rhs);
          }
        } else if (cmpOp != 0 || cmpIsConst) {
          throw Failure{"Set command combines compare and link."};
        }
        if (doSet) {
          uint16_t src = 0;
          uint8_t srcReg = 0;
          if (direct) {
            src = read16BE(b + 4);
          } else {
            srcReg = b[5];
            src = readRegOrThrow(srcReg);
          }
          applySetOperation(dest, setOp, src, srcReg, !direct);
        }
        if (cmdField != 0) {
          bool has = false;
          Transfer t = linkTransfer(cmdField, b[6], b[7], ctx, has);
          if (has) {
            outcome.hasTransfer = true;
            outcome.transfer = t;
            return outcome;
          }
        }
        continue;
      }

      if (type >= 4 && type <= 6) {
        // Compound compare/set/link forms.
        int setOp = b0 & 0x0F;
        if (setOp > 11)
          throw Failure{"Invalid set operation in DVD command."};
        bool setDirect = (b0 & 0x10) != 0;
        if (type >= 5 && setDirect && cmpIsConst)
          throw Failure{"DVD command combines direct set and direct compare."};
        int dest = b1 & 0x0F;

        auto setSource = [&]() -> std::pair<uint16_t, uint8_t> {
          if (type == 4) {
            if (setDirect)
              return {read16BE(b + 2), 0};
            return {readRegOrThrow(b[3]), b[3]};
          }
          // Types 5/6 share type 4's encoding: bytes 2-3 (constant) or byte 3 (register).
          if (setDirect)
            return {read16BE(b + 2), 0};
          return {readRegOrThrow(b[3]), b[3]};
        };
        auto doSet = [&]() {
          if (setOp == 0)
            return;
          auto [value, reg] = setSource();
          applySetOperation(dest, setOp, value, reg, !setDirect);
        };
        auto doLink = [&]() -> bool {
          bool has = false;
          Transfer t = linkTransfer(1, b[6], b[7], ctx, has);
          if (has) {
            outcome.hasTransfer = true;
            outcome.transfer = t;
          }
          return has;
        };

        if (type == 4) {
          // SetCLnk: set unconditionally, then conditionally link.
          doSet();
          bool condition = true;
          if (cmpOp != 0) {
            uint16_t rhs = cmpIsConst ? read16BE(b + 4) : readRegOrThrow(b[5]);
            condition = evaluateCompare(cmpOp, gprmValue(dest), rhs);
          }
          if (condition && doLink())
            return outcome;
        } else {
          // CSetCLnk (type 5) / CSetLnk (type 6).
          bool condition = true;
          if (cmpOp != 0) {
            uint16_t lhs = 0, rhs = 0;
            if (setDirect) {
              // Bytes 4-5 are the compare registers.
              lhs = readRegOrThrow(b[4]);
              rhs = readRegOrThrow(b[5]);
            } else {
              lhs = readRegOrThrow(b[3]);
              rhs = cmpIsConst ? read16BE(b + 4) : readRegOrThrow(b[5]);
            }
            condition = evaluateCompare(cmpOp, lhs, rhs);
          }
          if (type == 5) {
            if (condition) {
              doSet();
              if (doLink())
                return outcome;
            }
          } else {
            if (condition)
              doSet();
            if (doLink())
              return outcome;
          }
        }
        continue;
      }

      throw Failure{"Unsupported DVD command."};
    }
  } catch (const Failure &f) {
    outcome.ok = false;
    outcome.error = f.message;
    outcome.hasTransfer = false;
    return outcome;
  }
  return outcome;
}

VmOutcome Vm::executeOne(const NavCommand &command, const VmContext &ctx) {
  return executeList({command}, ctx);
}

} // namespace vidcore::dvdmenu
