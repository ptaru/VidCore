// Clean-room DVD menu tests using synthetic IFO/NAV bytes derived from published DVD-Video
// documentation; no disc fixtures exist, so fixtures are crafted in memory below.
#import <XCTest/XCTest.h>

#import "../VidCoreEngine/Demuxing/DVDMenuEngine.h"
#import "../VidCoreEngine/Demuxing/DVDMenuFormat.h"
#import "../VidCoreEngine/Demuxing/DVDNavigation.h"

#include <cstring>
#include <string>
#include <vector>

using namespace vidcore::dvdmenu;

namespace {

constexpr size_t kSector = 2048;

void put16(std::vector<uint8_t> &v, size_t off, uint16_t value) {
  v[off] = uint8_t(value >> 8);
  v[off + 1] = uint8_t(value & 0xFF);
}

void put32(std::vector<uint8_t> &v, size_t off, uint32_t value) {
  put16(v, off, uint16_t(value >> 16));
  put16(v, off + 2, uint16_t(value & 0xFFFF));
}

void putBytes(std::vector<uint8_t> &v, size_t off, const char *s) {
  for (size_t i = 0; s[i]; ++i)
    v[off + i] = uint8_t(s[i]);
}

NavCommand cmd(std::array<uint8_t, 8> b) {
  NavCommand c;
  c.bytes = b;
  return c;
}

struct TestButton {
  int x0 = 0, x1 = 0, y0 = 0, y1 = 0;
  int up = 0, down = 0, left = 0, right = 0;
  int scheme = 1;
  bool autoAction = false;
  NavCommand command;
};

std::vector<uint8_t> buildNavSector(const std::vector<TestButton> &buttons, int startingButton,
                                    int forceSelect, uint16_t vobId, uint8_t cellId,
                                    uint32_t payloadSectors, int forceAction = 0,
                                    uint32_t selectionEndPtm = 90000) {
  std::vector<uint8_t> s(kSector, 0);
  // Pack header.
  s[2] = 0x01;
  s[3] = 0xBA;
  // PCI packet at 0x26.
  s[0x28] = 0x01;
  s[0x29] = 0xBF;
  put16(s, 0x2A, 0x03D4);
  s[0x2C] = 0x00;
  put32(s, 0x39, 0);     // vobu_s_ptm
  put32(s, 0x3D, 45000); // vobu_e_ptm
  // HLI_GI at 0x8D.
  put16(s, 0x8D, 1); // hli_ss = new highlight information
  put32(s, 0x93, 45000);
  put32(s, 0x97, selectionEndPtm);
  s[0x9D] = uint8_t(startingButton);
  s[0x9E] = uint8_t(buttons.size());
  s[0x9F] = uint8_t(buttons.size()); // nsl_btn_ns: all numerically selectable
  s[0xA1] = uint8_t(forceSelect);
  s[0xA2] = uint8_t(forceAction);
  // SL_COLI scheme 1 at 0xA3.
  const uint8_t scheme1[8] = {0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0};
  memcpy(&s[0xA3], scheme1, 8);
  // BTN_IT entries at 0xBB, 18 bytes each.
  for (size_t i = 0; i < buttons.size(); ++i) {
    const auto &b = buttons[i];
    size_t off = 0xBB + i * 18;
    s[off + 0] = uint8_t((b.scheme << 6) | ((b.x0 >> 4) & 0x3F));
    s[off + 1] = uint8_t(((b.x0 & 0xF) << 4) | ((b.x1 >> 8) & 0x03));
    s[off + 2] = uint8_t(b.x1 & 0xFF);
    // auto_action_mode (2 bits, 1 = activate on selection), then y_start[9:4].
    s[off + 3] = uint8_t((b.autoAction ? 0x40 : 0x00) | ((b.y0 >> 4) & 0x3F));
    s[off + 4] = uint8_t(((b.y0 & 0xF) << 4) | ((b.y1 >> 8) & 0x03));
    s[off + 5] = uint8_t(b.y1 & 0xFF);
    s[off + 6] = uint8_t(b.up);
    s[off + 7] = uint8_t(b.down);
    s[off + 8] = uint8_t(b.left);
    s[off + 9] = uint8_t(b.right);
    memcpy(&s[off + 10], b.command.bytes.data(), 8);
  }
  // DSI packet at 0x400.
  s[0x402] = 0x01;
  s[0x403] = 0xBF;
  put16(s, 0x404, 0x03FA);
  s[0x406] = 0x01;
  put32(s, 0x40B, 0); // nv_pck_lbn
  put32(s, 0x40F, payloadSectors);
  put16(s, 0x41F, vobId);
  s[0x422] = cellId;
  // Cell elapsed BCD 01:02:03:04 at 0x423.
  s[0x423] = 0x01;
  s[0x424] = 0x02;
  s[0x425] = 0x03;
  s[0x426] = 0x04;
  return s;
}

std::vector<uint8_t> buildSpuData() {
  // Minimal SPU packet our decoder accepts: 10x4 area at the origin,
  // colour index 3, full alpha for index 3.
  std::vector<uint8_t> spu(31, 0);
  put16(spu, 0, 31); // total size
  put16(spu, 2, 8);  // command offset
  // Pixel runs at offset 4: two rows of (3,3,3,1) pixels of colour 3.
  spu[4] = 0xFF;
  spu[5] = 0xF7;
  spu[6] = 0xFF;
  spu[7] = 0xF7;
  size_t p = 8;
  put16(spu, p + 2, 0); // no next sequence
  p += 4;
  spu[p++] = 0x03; // SET_COLOR
  spu[p++] = 0x00;
  spu[p++] = 0x00;
  spu[p++] = 0x04; // SET_CONTR (alpha 15 for index 3)
  spu[p++] = 0xF0;
  spu[p++] = 0x00;
  spu[p++] = 0x05; // SET_DAREA x 0..9, y 0..3
  spu[p++] = 0x00;
  spu[p++] = 0x00;
  spu[p++] = 0x09;
  spu[p++] = 0x00;
  spu[p++] = 0x00;
  spu[p++] = 0x03;
  spu[p++] = 0x06; // SET_DSPXA top=4, bottom=0
  spu[p++] = 0x00;
  spu[p++] = 0x04;
  spu[p++] = 0x00;
  spu[p++] = 0x00;
  spu[p++] = 0xFF;
  return spu;
}

std::vector<uint8_t> buildSpuSector() {
  std::vector<uint8_t> s(kSector, 0);
  s[2] = 0x01;
  s[3] = 0xBA;
  size_t pos = 14;
  s[pos + 2] = 0x01;
  s[pos + 3] = 0xBD; // private stream 1 (sub-picture)
  auto spu = buildSpuData();
  uint16_t pesLen = uint16_t(3 + 1 + spu.size());
  put16(s, pos + 4, pesLen);
  s[pos + 6] = 0x80;
  s[pos + 8] = 0x00; // no extra PES header data
  s[pos + 9] = 0x20; // sub-picture stream 0
  memcpy(&s[pos + 10], spu.data(), spu.size());
  return s;
}

struct TestCell {
  uint32_t first = 0, last = 0;
  uint8_t still = 0;
  uint8_t commandNumber = 0;
  uint16_t vobId = 1;
  uint8_t cellId = 1;
};

std::vector<uint8_t> buildPgc(const std::vector<NavCommand> &pre,
                              const std::vector<NavCommand> &post,
                              const std::vector<NavCommand> &cellCmds,
                              const std::vector<uint8_t> &programMap,
                              const std::vector<TestCell> &cells) {
  size_t cmdOff = 0xEC;
  size_t cmdBytes = 8 + (pre.size() + post.size() + cellCmds.size()) * 8;
  size_t progOff = cmdOff + cmdBytes;
  if (progOff % 2)
    ++progOff;
  size_t cellOff = progOff + programMap.size();
  if (cellOff % 2)
    ++cellOff;
  size_t cellPosOff = cellOff + cells.size() * 24;
  std::vector<uint8_t> pgc(std::max(cellPosOff + cells.size() * 4, size_t(0xEC)), 0);
  pgc[2] = uint8_t(programMap.size());
  pgc[3] = uint8_t(cells.size());
  // CLUT entries (0, Y, Cr, Cb).
  for (int i = 0; i < 16; ++i) {
    pgc[0xA4 + i * 4 + 1] = uint8_t(16 + i * 14);
    pgc[0xA4 + i * 4 + 2] = 128;
    pgc[0xA4 + i * 4 + 3] = 128;
  }
  pgc[0x1C] = 0x80; // First sub-picture stream control: available, stream 0.
  put16(pgc, 0xE4, uint16_t(cmdOff));
  put16(pgc, 0xE6, uint16_t(progOff));
  put16(pgc, 0xE8, uint16_t(cellOff));
  put16(pgc, 0xEA, uint16_t(cellPosOff));
  put16(pgc, cmdOff + 0, uint16_t(pre.size()));
  put16(pgc, cmdOff + 2, uint16_t(post.size()));
  put16(pgc, cmdOff + 4, uint16_t(cellCmds.size()));
  put16(pgc, cmdOff + 6, uint16_t(cmdBytes - 1));
  size_t at = cmdOff + 8;
  for (auto *list : {&pre, &post, &cellCmds}) {
    for (auto &c : *list) {
      memcpy(&pgc[at], c.bytes.data(), 8);
      at += 8;
    }
  }
  for (size_t i = 0; i < programMap.size(); ++i)
    pgc[progOff + i] = programMap[i];
  for (size_t i = 0; i < cells.size(); ++i) {
    size_t off = cellOff + i * 24;
    pgc[off + 2] = cells[i].still;
    pgc[off + 3] = cells[i].commandNumber;
    put32(pgc, off + 8, cells[i].first);
    put32(pgc, off + 12, cells[i].first);
    put32(pgc, off + 16, cells[i].first);
    put32(pgc, off + 20, cells[i].last);
    size_t pos = cellPosOff + i * 4;
    put16(pgc, pos, cells[i].vobId);
    pgc[pos + 3] = cells[i].cellId;
  }
  return pgc;
}

void buildMenuUt(std::vector<uint8_t> &ifo, size_t tableOff, uint8_t luFlags, uint8_t category0,
                 const std::vector<uint8_t> &pgcBytes) {
  // UT header + LU entry (16 bytes), LU header + entry (16 bytes), then PGC.
  put16(ifo, tableOff + 0, 1);
  put32(ifo, tableOff + 4, uint32_t(32 + pgcBytes.size() - 1));
  ifo[tableOff + 8] = 'e';
  ifo[tableOff + 9] = 'n';
  ifo[tableOff + 11] = luFlags;
  put32(ifo, tableOff + 12, 16);
  size_t lu = tableOff + 16;
  put16(ifo, lu + 0, 1);
  put32(ifo, lu + 4, uint32_t(16 + pgcBytes.size() - 1));
  ifo[lu + 8] = category0;
  put32(ifo, lu + 12, 16);
  memcpy(&ifo[lu + 16], pgcBytes.data(), pgcBytes.size());
}

std::vector<uint8_t> buildVmgIfo() {
  std::vector<uint8_t> ifo(4 * kSector, 0);
  putBytes(ifo, 0, "DVDVIDEO-VMG");
  put32(ifo, 0xC4, 1); // TT_SRPT sector 1
  put32(ifo, 0xC8, 2); // VMGM_PGCI_UT sector 2
  put32(ifo, 0xD8, 3); // VMGM_C_ADT sector 3
  // TT_SRPT: one title in VTS 1, title 1.
  size_t tt = kSector;
  put16(ifo, tt + 0, 1);
  put32(ifo, tt + 4, 19);
  ifo[tt + 9] = 1;
  put16(ifo, tt + 10, 1);
  ifo[tt + 14] = 1;
  ifo[tt + 15] = 1;
  // VMGM menu PGC: JumpSS VTSM root of VTS 1.
  auto pgc = buildPgc({cmd({0x30, 0x06, 0x00, 0x01, 0x01, 0x83, 0x00, 0x00})}, {}, {}, {}, {});
  buildMenuUt(ifo, 2 * kSector, 0x80, 0x82, pgc);
  // VMGM_C_ADT: one dummy entry.
  size_t adt = 3 * kSector;
  put16(ifo, adt + 0, 1);
  put32(ifo, adt + 4, 19);
  put16(ifo, adt + 8, 1);
  ifo[adt + 10] = 1;
  return ifo;
}

std::vector<uint8_t> buildVtsIfo(const std::vector<NavCommand> &titlePre,
                                 uint32_t menuProhibitedOps = 0, uint16_t menuGoUp = 0,
                                 uint32_t titleProhibitedOps = 0) {
  std::vector<uint8_t> ifo(5 * kSector, 0);
  putBytes(ifo, 0, "DVDVIDEO-VTS");
  put32(ifo, 0xC8, 1); // VTS_PTT_SRPT
  put32(ifo, 0xCC, 2); // VTS_PGCI
  put32(ifo, 0xD0, 3); // VTSM_PGCI_UT
  put32(ifo, 0xD8, 4); // VTSM_C_ADT
  // PTT_SRPT: title 1 has one chapter -> PGCN 1, program 1.
  size_t ptt = kSector;
  put16(ifo, ptt + 0, 1);
  put32(ifo, ptt + 4, 15);
  put32(ifo, ptt + 8, 12);
  put16(ifo, ptt + 12, 1);
  put16(ifo, ptt + 14, 1);
  // Title PGCI: one entry PGC for VTS title 1.
  auto titlePgc = buildPgc(titlePre, {}, {}, {1}, {TestCell{0, 0, 0, 0, 1, 1}});
  put32(titlePgc, 0x08, titleProhibitedOps); // PGC_UOP_CTL
  size_t pgci = 2 * kSector;
  put16(ifo, pgci + 0, 1);
  put32(ifo, pgci + 4, uint32_t(16 + titlePgc.size() - 1));
  ifo[pgci + 8] = 0x81;
  put32(ifo, pgci + 12, 16);
  memcpy(&ifo[pgci + 16], titlePgc.data(), titlePgc.size());
  // Menu UT: root entry PGC with one cell spanning sectors 0..3.
  auto menuPgc = buildPgc({}, {}, {}, {1}, {TestCell{0, 3, 255, 0, 1, 1}});
  put32(menuPgc, 0x08, menuProhibitedOps); // PGC_UOP_CTL
  put16(menuPgc, 0xA0, menuGoUp);          // GoUp PGCN
  buildMenuUt(ifo, 3 * kSector, 0x80, 0x83, menuPgc);
  // VTSM_C_ADT: VOB 1 cell 1 -> sectors 0..3.
  size_t adt = 4 * kSector;
  put16(ifo, adt + 0, 1);
  put32(ifo, adt + 4, 19);
  put16(ifo, adt + 8, 1);
  ifo[adt + 10] = 1;
  put32(ifo, adt + 12, 0);
  put32(ifo, adt + 16, 3);
  return ifo;
}

bool writeBytes(const std::vector<uint8_t> &bytes, const std::string &path) {
  NSData *data = [NSData dataWithBytes:bytes.data() length:bytes.size()];
  return [data writeToFile:[NSString stringWithUTF8String:path.c_str()] atomically:NO];
}

struct SyntheticDisc {
  NSURL *rootURL = nil;
  NSURL *videoTSURL = nil;
};

SyntheticDisc writeSyntheticDisc(const std::vector<NavCommand> &titlePre, NavCommand button1,
                                 NavCommand button2, int forceAction = 0,
                                 uint32_t selectionEndPtm = 90000,
                                 uint32_t menuProhibitedOps = 0,
                                 uint16_t menuGoUp = 0, uint32_t titleProhibitedOps = 0) {
  NSFileManager *fm = NSFileManager.defaultManager;
  std::string root = (NSTemporaryDirectory().UTF8String ?: "") +
      (std::string("DVDMenuTest-") + [NSUUID.UUID.UUIDString UTF8String]);
  std::string videoTS = root + "/VIDEO_TS";
  [fm createDirectoryAtPath:[NSString stringWithUTF8String:videoTS.c_str()]
      withIntermediateDirectories:YES attributes:nil error:nil];

  std::vector<TestButton> buttons = {
      TestButton{10, 100, 10, 40, 0, 2, 0, 2, 1, false, button1},
      TestButton{10, 100, 60, 90, 1, 0, 0, 0, 1, true, button2},
  };
  auto nav = buildNavSector(buttons, 1, 1, 1, 1, 3, forceAction, selectionEndPtm);
  std::vector<uint8_t> menuVob;
  menuVob.insert(menuVob.end(), nav.begin(), nav.end());
  auto spu = buildSpuSector();
  menuVob.insert(menuVob.end(), spu.begin(), spu.end());
  menuVob.insert(menuVob.end(), kSector * 2, 0);

  writeBytes(buildVmgIfo(), videoTS + "/VIDEO_TS.IFO");
  writeBytes(std::vector<uint8_t>(kSector, 0), videoTS + "/VIDEO_TS.VOB");
  writeBytes(buildVtsIfo(titlePre, menuProhibitedOps, menuGoUp, titleProhibitedOps), videoTS + "/VTS_01_0.IFO");
  writeBytes(menuVob, videoTS + "/VTS_01_0.VOB");
  writeBytes(std::vector<uint8_t>(kSector, 0), videoTS + "/VTS_01_1.VOB");

  SyntheticDisc disc;
  disc.rootURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:root.c_str()] isDirectory:YES];
  disc.videoTSURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:videoTS.c_str()] isDirectory:YES];
  return disc;
}

NavCommand jumpVtsTt(uint8_t title) { return cmd({0x30, 0x03, 0, 0, 0, title, 0, 0}); }
NavCommand rsmCommand() { return cmd({0x20, 0x01, 0, 0, 0, 0, 0, 0x10}); }
NavCommand linkGoUpPgc() { return cmd({0x20, 0x01, 0, 0, 0, 0, 0, 0x0C}); }
NavCommand callSsVtsmRoot() { return cmd({0x30, 0x08, 0, 0, 0, 0x83, 0, 0}); }

} // namespace

@interface DVDMenuNavigationTests : XCTestCase
@end

@implementation DVDMenuNavigationTests

- (void)testPciParsingFromSyntheticBytes {
  TestButton b1{10, 100, 10, 40, 0, 2, 0, 2, 1, false, jumpVtsTt(1)};
  TestButton b2{10, 100, 60, 90, 1, 0, 0, 0, 1, true, rsmCommand()};
  auto sector = buildNavSector({b1, b2}, 1, 2, 1, 1, 3);
  PciPacket pci;
  XCTAssertTrue(parsePciPacket(sector.data(), sector.size(), pci));
  XCTAssertEqual(pci.hli.status, 1);
  XCTAssertEqual(pci.hli.buttonCount, 2);
  XCTAssertEqual(pci.hli.startingButton, 1);
  XCTAssertEqual(pci.hli.forceSelect, 2);
  XCTAssertEqual(pci.startPtm, 0u);
  XCTAssertEqual(pci.endPtm, 45000u);
  XCTAssertEqual(pci.hli.buttons.size(), size_t(2));

  const ButtonInfo &first = pci.hli.buttons[0];
  XCTAssertEqual(first.number, 1);
  XCTAssertEqual(first.xStart, 10);
  XCTAssertEqual(first.xEnd, 100);
  XCTAssertEqual(first.yStart, 10);
  XCTAssertEqual(first.yEnd, 40);
  XCTAssertEqual(first.down, 2);
  XCTAssertEqual(first.right, 2);
  XCTAssertEqual(first.colorScheme, 1);
  XCTAssertEqual(first.selectionPalette, 0x12345678u);
  XCTAssertEqual(first.actionPalette, 0x9ABCDEF0u);
  XCTAssertEqual(first.command, jumpVtsTt(1));
  XCTAssertFalse(first.autoAction);

  const ButtonInfo &second = pci.hli.buttons[1];
  XCTAssertEqual(second.number, 2);
  XCTAssertEqual(second.yStart, 60);
  XCTAssertEqual(second.up, 1);
  XCTAssertTrue(second.autoAction);
  XCTAssertEqual(second.command, rsmCommand());
}

- (void)testDsiParsingFromSyntheticBytes {
  TestButton b1{10, 100, 10, 40, 0, 2, 0, 2, 1, false, jumpVtsTt(1)};
  auto sector = buildNavSector({b1}, 1, 1, 7, 3, 5);
  DsiPacket dsi;
  XCTAssertTrue(parseDsiPacket(sector.data(), sector.size(), dsi));
  XCTAssertEqual(dsi.vobuEa, 5u);
  XCTAssertEqual(dsi.vobId, 7);
  XCTAssertEqual(dsi.cellId, 3);
  uint64_t expected = ((1ULL * 3600 + 2 * 60 + 3) * 90000ULL) + 4 * 3000;
  XCTAssertEqual(dsi.cellElapsed90k, expected);
}

- (void)testButtonDirectionSelection {
  HighlightInfo hli;
  hli.startingButton = 1;
  hli.buttonCount = 4;
  auto makeButton = [](int number, int x0, int x1, int y0, int y1, int up, int down, int left,
                       int right) {
    ButtonInfo b;
    b.number = number;
    b.index = number - 1;
    b.xStart = uint16_t(x0);
    b.xEnd = uint16_t(x1);
    b.yStart = uint16_t(y0);
    b.yEnd = uint16_t(y1);
    b.up = up;
    b.down = down;
    b.left = left;
    b.right = right;
    return b;
  };
  hli.buttons = {
      makeButton(1, 10, 100, 10, 40, 0, 3, 0, 2),
      makeButton(2, 200, 300, 10, 40, 0, 0, 1, 0),
      makeButton(3, 10, 100, 60, 90, 1, 0, 0, 4),
      makeButton(4, 200, 300, 60, 90, 0, 0, 0, 0),
  };
  // Authored adjacency wins.
  XCTAssertEqual(buttonNumberInDirection(hli, 1, Direction::Down), 3);
  XCTAssertEqual(buttonNumberInDirection(hli, 1, Direction::Right), 2);
  XCTAssertEqual(buttonNumberInDirection(hli, 3, Direction::Up), 1);
  // Geometric fallback: up from button 4 lands on button 2 above it.
  XCTAssertEqual(buttonNumberInDirection(hli, 4, Direction::Up), 2);
  // Mouse selection.
  XCTAssertEqual(buttonNumberAtPoint(hli, 50, 70), 3);
  XCTAssertEqual(buttonNumberAtPoint(hli, 250, 20), 2);
  XCTAssertEqual(buttonNumberAtPoint(hli, 150, 200), 0);
}

- (void)testVmRegisterSetCompareAndJump {
  Vm vm;
  VmContext ctx;
  Pgc pgc;
  pgc.programMap = {1};
  pgc.number = 1;
  ctx.pgc = &pgc;

  auto run = [&](NavCommand c) { return vm.executeOne(c, ctx); };

  XCTAssertTrue(run(cmd({0x71, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00})).ok); // G0 = 2
  XCTAssertEqual(vm.gprm[0], 2);
  XCTAssertTrue(run(cmd({0x61, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00})).ok); // G1 = G0
  XCTAssertEqual(vm.gprm[1], 2);
  XCTAssertTrue(run(cmd({0x73, 0x00, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00})).ok); // G0 += 3
  XCTAssertEqual(vm.gprm[0], 5);
  XCTAssertTrue(run(cmd({0x79, 0x00, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00})).ok); // G0 &= 6
  XCTAssertEqual(vm.gprm[0], 4);

  // Conditional set against a constant: G2 = 7 only when G1 == 2.
  auto condSet = cmd({0x71, 0xA0, 0x01, 0x02, 0x00, 0x07, 0x00, 0x02});
  XCTAssertTrue(run(condSet).ok);
  XCTAssertEqual(vm.gprm[2], 7);
  auto condSetFalse = cmd({0x71, 0xA0, 0x01, 0x02, 0x00, 0x09, 0x00, 0x03});
  condSetFalse.bytes[5] = 9;
  XCTAssertTrue(run(condSetFalse).ok);
  XCTAssertEqual(vm.gprm[2], 7);

  // Conditional JumpTT (register == register) is false: G1 (2) != G0 (4).
  VmOutcome noJump = run(cmd({0x30, 0x22, 0, 0, 0, 9, 0x01, 0x00}));
  XCTAssertTrue(noJump.ok);
  XCTAssertFalse(noJump.hasTransfer);
  // Unconditional JumpTT to title 3.
  VmOutcome jump = run(cmd({0x30, 0x02, 0, 0, 0, 3, 0, 0}));
  XCTAssertTrue(jump.ok);
  XCTAssertTrue(jump.hasTransfer);
  XCTAssertEqual(jump.transfer.kind, TransferKind::JumpTitle);
  XCTAssertEqual(jump.transfer.titleNumber, 3);
}

- (void)testVmCallExitAndSystemSets {
  Vm vm;
  VmContext ctx;

  VmOutcome call = vm.executeOne(cmd({0x30, 0x08, 0, 0, 4, 0x83, 0, 0}), ctx);
  XCTAssertTrue(call.ok);
  XCTAssertTrue(call.hasTransfer);
  XCTAssertEqual(call.transfer.kind, TransferKind::CallSsVtsm);
  XCTAssertEqual(call.transfer.menuType, 3);
  XCTAssertEqual(call.transfer.rsmCell, 4);

  XCTAssertTrue(vm.executeOne(cmd({0x71, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00}), ctx).ok);
  VmOutcome exitFalse = vm.executeOne(cmd({0x30, 0x21, 0, 0, 0, 0, 0x00, 0x01}), ctx);
  XCTAssertTrue(exitFalse.ok);
  XCTAssertFalse(exitFalse.hasTransfer);
  VmOutcome exitTrue = vm.executeOne(cmd({0x30, 0x31, 0, 0, 0, 0, 0x00, 0x01}), ctx);
  XCTAssertTrue(exitTrue.hasTransfer);
  XCTAssertEqual(exitTrue.transfer.kind, TransferKind::Exit);

  // SetSTN direct: audio track 1, sub-picture on track 2, angle 1.
  XCTAssertTrue(vm.executeOne(cmd({0x51, 0x00, 0x00, 0x81, 0xC2, 0x81, 0, 0}), ctx).ok);
  XCTAssertEqual(vm.sprm[1], 1);
  XCTAssertEqual(vm.sprm[2], 0x42);
  XCTAssertEqual(vm.sprm[3], 1);

  // SetHL_BTNN direct 2048 -> button 2.
  XCTAssertTrue(vm.executeOne(cmd({0x56, 0x00, 0x00, 0x00, 0x08, 0x00, 0, 0}), ctx).ok);
  XCTAssertEqual(vm.highlightedButton(), 2);
}

- (void)testVmUnsupportedAndInvalidCommandsFailCleanly {
  Vm vm;
  VmContext ctx;
  VmOutcome type7 = vm.executeOne(cmd({0xE0, 0x00, 0, 0, 0, 0, 0, 0}), ctx);
  XCTAssertFalse(type7.ok);
  XCTAssertFalse(type7.error.empty());

  VmOutcome badRegister = vm.executeOne(cmd({0x61, 0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00}), ctx);
  XCTAssertFalse(badRegister.ok);

}

- (void)testButtonGeometryFromSpecLayout {
  // A BTN_IT entry written out by hand from the published layout:
  // colour 1, x 10..100, auto-action mode 1, y 300..400, up 2, down 3,
  // left 4, right 5, then the 8-byte command.
  TestButton placeholder{0, 1, 0, 1, 0, 0, 0, 0, 1, false, rsmCommand()};
  auto sector = buildNavSector({placeholder}, 1, 1, 1, 1, 3);
  const uint8_t entry[10] = {0x40, 0xA0, 0x64, 0x52, 0xC1, 0x90, 0x02, 0x03, 0x04, 0x05};
  memcpy(&sector[0xBB], entry, sizeof(entry));
  PciPacket pci;
  XCTAssertTrue(parsePciPacket(sector.data(), sector.size(), pci));
  const ButtonInfo &b = pci.hli.buttons.at(0);
  XCTAssertEqual(b.colorScheme, 1);
  XCTAssertEqual(b.xStart, 10);
  XCTAssertEqual(b.xEnd, 100);
  XCTAssertTrue(b.autoAction);
  XCTAssertEqual(b.yStart, 300);
  XCTAssertEqual(b.yEnd, 400);
  XCTAssertEqual(b.up, 2);
  XCTAssertEqual(b.down, 3);
  XCTAssertEqual(b.left, 4);
  XCTAssertEqual(b.right, 5);
  // Reserved auto-action modes 2 and 3 are not auto-action.
  sector[0xBB + 3] = 0x92;
  XCTAssertTrue(parsePciPacket(sector.data(), sector.size(), pci));
  XCTAssertFalse(pci.hli.buttons.at(0).autoAction);
  XCTAssertEqual(pci.hli.buttons.at(0).yStart, 300);
}

- (void)testVmListContinuesPastFalseCompareAndNops {
  Vm vm;
  VmContext ctx;
  std::vector<NavCommand> list = {
      // SetHL_BTNN direct 0x0800 only if G0 != G1 (both 0): false.
      cmd({0x56, 0x30, 0x00, 0x00, 0x08, 0x00, 0x00, 0x01}),
      cmd({0x40, 0x00, 0, 0, 0, 0, 0, 0}),           // SetSystem NOP.
      cmd({0x00, 0x00, 0, 0, 0, 0, 0, 0}),           // Special NOP.
      cmd({0x60, 0x00, 0, 0, 0, 0, 0, 0}),           // Set NOP.
      cmd({0x71, 0x00, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00}), // G0 = 5.
      // Set with false compare: G1 = 9 only if G0 == 0.
      cmd({0x71, 0xA0, 0x00, 0x01, 0x00, 0x09, 0x00, 0x00}),
      cmd({0x71, 0x00, 0x00, 0x02, 0x00, 0x07, 0x00, 0x00}), // G2 = 7.
  };
  VmOutcome outcome = vm.executeList(list, ctx);
  XCTAssertTrue(outcome.ok, @"%s", outcome.error.c_str());
  XCTAssertFalse(outcome.hasTransfer);
  XCTAssertEqual(vm.highlightedButton(), 1);
  XCTAssertEqual(vm.gprm[0], 5);
  XCTAssertEqual(vm.gprm[1], 0);
  XCTAssertEqual(vm.gprm[2], 7);
}

- (void)testVmCompoundSetCompareLinkForms {
  Pgc pgc;
  pgc.number = 1;
  pgc.programMap = {1, 2};
  VmContext ctx;
  ctx.pgc = &pgc;

  // Type 4 SetCLnk: G1 = G3 (register source in byte 3), then LinkNextPG
  // if G1 == 4.
  {
    Vm vm;
    vm.gprm[3] = 4;
    VmOutcome o = vm.executeOne(cmd({0x81, 0xA1, 0x00, 0x03, 0x00, 0x04, 0x00, 0x06}), ctx);
    XCTAssertTrue(o.ok);
    XCTAssertEqual(vm.gprm[1], 4);
    XCTAssertTrue(o.hasTransfer);
    XCTAssertEqual(o.transfer.kind, TransferKind::SameDomainProgram);
    XCTAssertEqual(o.transfer.program, 2);
  }
  // Type 5 CSetCLnk with a register set source: byte 3 is both the
  // compare's left register and the set source; byte 2 is unused.
  // If G3 == 5 then G2 += G3 and LinkTopPGC.
  {
    Vm vm;
    vm.gprm[2] = 10;
    vm.gprm[3] = 5;
    vm.gprm[0x0F] = 0xEE; // Would be read if byte 2 were used.
    VmOutcome o = vm.executeOne(cmd({0xA3, 0xA2, 0x0F, 0x03, 0x00, 0x05, 0x00, 0x09}), ctx);
    XCTAssertTrue(o.ok, @"%s", o.error.c_str());
    XCTAssertEqual(vm.gprm[2], 15);
    XCTAssertTrue(o.hasTransfer);
    XCTAssertEqual(o.transfer.kind, TransferKind::SameDomainPgc);
    // Same command with a false compare: no set and no link.
    o = vm.executeOne(cmd({0xA3, 0xA2, 0x0F, 0x03, 0x00, 0x06, 0x00, 0x09}), ctx);
    XCTAssertTrue(o.ok);
    XCTAssertEqual(vm.gprm[2], 15);
    XCTAssertFalse(o.hasTransfer);
  }
  // Type 5 with a direct set: compare registers in bytes 4-5.
  {
    Vm vm;
    vm.gprm[6] = 3;
    vm.gprm[7] = 3;
    VmOutcome o = vm.executeOne(cmd({0xB1, 0x21, 0x01, 0x2C, 0x06, 0x07, 0x00, 0x00}), ctx);
    XCTAssertTrue(o.ok, @"%s", o.error.c_str());
    XCTAssertEqual(vm.gprm[1], 300);
    XCTAssertFalse(o.hasTransfer);
  }
  // Type 6 CSetLnk: set only when the compare holds (G3 == 2 is false),
  // link always.
  {
    Vm vm;
    vm.gprm[3] = 8;
    VmOutcome o = vm.executeOne(cmd({0xC1, 0xA2, 0x00, 0x03, 0x00, 0x02, 0x00, 0x09}), ctx);
    XCTAssertTrue(o.ok);
    XCTAssertEqual(vm.gprm[2], 0);
    XCTAssertTrue(o.hasTransfer);
  }
}

- (void)testVmArithmeticSaturates {
  Vm vm;
  VmContext ctx;
  auto run = [&](NavCommand c) { return vm.executeOne(c, ctx); };
  XCTAssertTrue(run(cmd({0x71, 0x00, 0x00, 0x00, 0xFF, 0xF0, 0x00, 0x00})).ok); // G0 = 0xFFF0
  XCTAssertTrue(run(cmd({0x73, 0x00, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00})).ok); // G0 += 0x20
  XCTAssertEqual(vm.gprm[0], 0xFFFF);
  XCTAssertTrue(run(cmd({0x71, 0x00, 0x00, 0x01, 0x00, 0x03, 0x00, 0x00})).ok); // G1 = 3
  XCTAssertTrue(run(cmd({0x74, 0x00, 0x00, 0x01, 0x00, 0x05, 0x00, 0x00})).ok); // G1 -= 5
  XCTAssertEqual(vm.gprm[1], 0);
  XCTAssertTrue(run(cmd({0x71, 0x00, 0x00, 0x02, 0x10, 0x00, 0x00, 0x00})).ok); // G2 = 0x1000
  XCTAssertTrue(run(cmd({0x75, 0x00, 0x00, 0x02, 0x00, 0x20, 0x00, 0x00})).ok); // G2 *= 0x20
  XCTAssertEqual(vm.gprm[2], 0xFFFF);
  XCTAssertTrue(run(cmd({0x76, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00})).ok); // G3 /= 0
  XCTAssertEqual(vm.gprm[3], 0xFFFF);
  XCTAssertTrue(run(cmd({0x77, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00})).ok); // G4 %= 0
  XCTAssertEqual(vm.gprm[4], 0xFFFF);
  // SPRM source with add (only mov/and/or/xor are customary) is accepted.
  XCTAssertTrue(run(cmd({0x63, 0x00, 0x00, 0x05, 0x00, 0x84, 0x00, 0x00})).ok); // G5 += SPRM4
  XCTAssertEqual(vm.gprm[5], 1);
}

- (void)testVmHighlightAndFieldMasks {
  Vm vm;
  Pgc pgc;
  pgc.number = 1;
  pgc.programMap = {1};
  VmContext ctx;
  ctx.pgc = &pgc;
  // SetHL_BTNN keeps only bits 15-10, and button 0 leaves it unchanged.
  XCTAssertTrue(vm.executeOne(cmd({0x56, 0x00, 0x00, 0x00, 0x0C, 0xFF, 0, 0}), ctx).ok);
  XCTAssertEqual(vm.sprm[8], 0x0C00);
  XCTAssertTrue(vm.executeOne(cmd({0x56, 0x00, 0x00, 0x00, 0x03, 0xFF, 0, 0}), ctx).ok);
  XCTAssertEqual(vm.sprm[8], 0x0C00);
  // LinkPGCN ignores the reserved top bit.
  VmOutcome link = vm.executeOne(cmd({0x20, 0x04, 0, 0, 0, 0, 0x80, 0x03}), ctx);
  XCTAssertTrue(link.ok);
  XCTAssertEqual(link.transfer.pgcn, 3);
  // JumpVTS_PTT: 7-bit title, 10-bit PTT.
  VmOutcome jump = vm.executeOne(cmd({0x30, 0x05, 0xFC, 0x05, 0, 0x82, 0, 0}), ctx);
  XCTAssertTrue(jump.ok);
  XCTAssertEqual(jump.transfer.titleNumber, 2);
  XCTAssertEqual(jump.transfer.ptt, 5);
  // JumpSS VMGM PGC: 15-bit PGC number; FP with reserved bits still works.
  VmOutcome ss = vm.executeOne(cmd({0x30, 0x06, 0x80, 0x07, 0, 0xC0, 0, 0}), ctx);
  XCTAssertTrue(ss.ok);
  XCTAssertEqual(ss.transfer.pgcn, 7);
  VmOutcome fp = vm.executeOne(cmd({0x30, 0x06, 0, 0, 0, 0x05, 0, 0}), ctx);
  XCTAssertTrue(fp.ok);
  XCTAssertEqual(fp.transfer.kind, TransferKind::JumpSsFp);
  // SetNVTMR: 15-bit PGC number, and each write re-arms the timer.
  uint32_t generation = vm.navTimerGeneration;
  XCTAssertTrue(vm.executeOne(cmd({0x52, 0x00, 0x00, 0x0A, 0x80, 0x03, 0, 0}), ctx).ok);
  XCTAssertEqual(vm.sprm[9], 10);
  XCTAssertEqual(vm.sprm[10], 3);
  XCTAssertEqual(vm.navTimerGeneration, generation + 1);
}

- (void)testPgcParsingFromSyntheticIfo {
  auto vts = buildVtsIfo({callSsVtsmRoot()});
  auto title = findVtsTitleEntryPgc(vts, 1);
  XCTAssertTrue(title.has_value());
  XCTAssertEqual(title->number, 1);
  XCTAssertEqual(title->entryTitleNumber, 1);
  XCTAssertEqual(title->cells.size(), size_t(1));
  XCTAssertEqual(title->preCommands.size(), size_t(1));
  XCTAssertEqual(title->preCommands[0], callSsVtsmRoot());

  auto menu = findVtsMenuPgc(vts, 3);
  XCTAssertTrue(menu.has_value());
  XCTAssertEqual(menu->cells.size(), size_t(1));
  XCTAssertEqual(menu->cells[0].firstSector, 0u);
  XCTAssertEqual(menu->cells[0].lastSector, 3u);
  XCTAssertEqual(menu->cells[0].stillTime, 255);

  int vtsNum = 0, vtsTtn = 0;
  XCTAssertTrue(globalTitleLocation(buildVmgIfo(), 1, vtsNum, vtsTtn));
  XCTAssertEqual(vtsNum, 1);
  XCTAssertEqual(vtsTtn, 1);

  int pgcn = 0, pgn = 0;
  XCTAssertTrue(vtsPttForTitle(vts, 1, 1, pgcn, pgn));
  XCTAssertEqual(pgcn, 1);
  XCTAssertEqual(pgn, 1);

  uint32_t first = 0, last = 0;
  XCTAssertTrue(menuCellAddress(vts, false, 1, 1, first, last));
  XCTAssertEqual(first, 0u);
  XCTAssertEqual(last, 3u);
}

- (void)testSyntheticDiscMenuToTitle {
  auto disc = writeSyntheticDisc({}, jumpVtsTt(1), rsmCommand());
  NSError *error = nil;
  DVDNavigation *nav = [[DVDNavigation alloc] initWithURL:disc.rootURL error:&error];
  XCTAssertNotNil(nav, @"%@", error);
  XCTAssertNil(nav.failure);
  XCTAssertEqualObjects(nav.playlistID, @"menu:1:0:3");
  XCTAssertTrue(nav.overlay != nullptr);

  NSInteger revision = nav.overlayRevision;
  [nav sendAction:HDMVMenuActionDown];
  XCTAssertGreaterThan(nav.overlayRevision, revision);
  revision = nav.overlayRevision;
  [nav sendAction:HDMVMenuActionUp];
  XCTAssertGreaterThan(nav.overlayRevision, revision);

  [nav clickAtX:55.0 / 720.0 y:25.0 / 480.0];
  XCTAssertNil(nav.failure);
  XCTAssertEqualObjects(nav.playlistID, @"Title 1");

  [NSFileManager.defaultManager removeItemAtURL:disc.rootURL error:nil];
}

- (void)testSyntheticDiscCallAndResume {
  // The title PGC calls the VTSM root menu first; the menu's second
  // button issues RSM, which must land back in the title.
  auto disc = writeSyntheticDisc({callSsVtsmRoot()}, jumpVtsTt(1), rsmCommand());
  NSError *error = nil;
  DVDNavigation *nav = [[DVDNavigation alloc] initWithURL:disc.rootURL error:&error];
  XCTAssertNotNil(nav, @"%@", error);
  XCTAssertEqualObjects(nav.playlistID, @"menu:1:0:3");
  XCTAssertTrue(nav.overlay != nullptr);

  [nav clickAtX:55.0 / 720.0 y:25.0 / 480.0];
  XCTAssertNil(nav.failure);
  XCTAssertEqualObjects(nav.playlistID, @"menu:1:0:3");
  XCTAssertTrue(nav.overlay != nullptr);

  [nav sendAction:HDMVMenuActionDown];
  [nav sendAction:HDMVMenuActionActivate];
  XCTAssertNil(nav.failure);
  XCTAssertEqualObjects(nav.playlistID, @"Title 1");

  [NSFileManager.defaultManager removeItemAtURL:disc.rootURL error:nil];
}

- (void)testSyntheticDiscForceActionTimeout {
  // foac_btnn = 1 with a 0.5 s button-selection window: the menu must
  // activate button 1 by itself once the deadline passes.
  auto disc = writeSyntheticDisc({}, jumpVtsTt(1), rsmCommand(), 1, 45000);
  NSError *error = nil;
  DVDNavigation *nav = [[DVDNavigation alloc] initWithURL:disc.rootURL error:&error];
  XCTAssertNotNil(nav, @"%@", error);
  XCTAssertEqualObjects(nav.playlistID, @"menu:1:0:3");

  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.65]];
  [nav advanceToTime:0];
  XCTAssertNil(nav.failure);
  XCTAssertEqualObjects(nav.playlistID, @"Title 1");

  [NSFileManager.defaultManager removeItemAtURL:disc.rootURL error:nil];
}

- (void)testSyntheticDiscHonoursButtonProhibition {
  // PGC_UOP_CTL bit 17 forbids button selection and activation.
  auto disc = writeSyntheticDisc({}, jumpVtsTt(1), rsmCommand(), 0, 90000, 1u << 17);
  NSError *error = nil;
  DVDNavigation *nav = [[DVDNavigation alloc] initWithURL:disc.rootURL error:&error];
  XCTAssertNotNil(nav, @"%@", error);
  NSInteger revision = nav.overlayRevision;
  [nav sendAction:HDMVMenuActionDown];
  XCTAssertEqual(nav.overlayRevision, revision);
  [nav clickAtX:55.0 / 720.0 y:25.0 / 480.0];
  XCTAssertNil(nav.failure);
  XCTAssertEqualObjects(nav.playlistID, @"menu:1:0:3");

  [NSFileManager.defaultManager removeItemAtURL:disc.rootURL error:nil];
}

- (void)testSyntheticDiscResumesAtTitlePosition {
  auto disc = writeSyntheticDisc({}, jumpVtsTt(1), rsmCommand());
  NSError *error = nil;
  DVDNavigation *nav = [[DVDNavigation alloc] initWithURL:disc.rootURL error:&error];
  XCTAssertNotNil(nav, @"%@", error);
  [nav clickAtX:55.0 / 720.0 y:25.0 / 480.0];
  XCTAssertEqualObjects(nav.playlistID, @"Title 1");

  // Play to 42 s, call the menu, then RSM from its second button.
  [nav advanceToTime:42.0];
  [nav sendAction:HDMVMenuActionTopMenu];
  XCTAssertEqualObjects(nav.playlistID, @"menu:1:0:3");
  NSInteger seekRevision = nav.seekRevision;
  [nav sendAction:HDMVMenuActionDown];
  [nav sendAction:HDMVMenuActionActivate];
  XCTAssertNil(nav.failure);
  XCTAssertEqualObjects(nav.playlistID, @"Title 1");
  XCTAssertGreaterThan(nav.seekRevision, seekRevision);
  XCTAssertEqualWithAccuracy(nav.seekTime, 42.0, 0.001);

  [NSFileManager.defaultManager removeItemAtURL:disc.rootURL error:nil];
}

- (void)testGoUpToFFFFResumesWhenAResumePointExists {
  // Button 1 enters the title, whose pre-command calls the root menu back
  // (saving a resume point). The menu's GoUp PGCN is 0xFFFF, so
  // LinkGoUpPGC from button 2 returns to the title.
  auto disc = writeSyntheticDisc({callSsVtsmRoot()}, jumpVtsTt(1), linkGoUpPgc(), 0, 90000, 0,
                                 0xFFFF);
  NSError *error = nil;
  DVDNavigation *nav = [[DVDNavigation alloc] initWithURL:disc.rootURL error:&error];
  XCTAssertNotNil(nav, @"%@", error);
  XCTAssertEqualObjects(nav.playlistID, @"menu:1:0:3");
  [nav clickAtX:55.0 / 720.0 y:25.0 / 480.0];
  XCTAssertNil(nav.failure);
  XCTAssertEqualObjects(nav.playlistID, @"menu:1:0:3");
  [nav sendAction:HDMVMenuActionDown];
  [nav sendAction:HDMVMenuActionActivate];
  XCTAssertNil(nav.failure);
  XCTAssertEqualObjects(nav.playlistID, @"Title 1");

  [NSFileManager.defaultManager removeItemAtURL:disc.rootURL error:nil];
}

- (void)testGoUpToFFFFWithoutResumePointFails {
  // Reached from the VMGM, so nothing to resume: fail visibly, not stop.
  auto disc = writeSyntheticDisc({}, linkGoUpPgc(), rsmCommand(), 0, 90000, 0, 0xFFFF);
  NSError *error = nil;
  DVDNavigation *nav = [[DVDNavigation alloc] initWithURL:disc.rootURL error:&error];
  XCTAssertNotNil(nav, @"%@", error);
  XCTAssertNil(nav.failure);
  [nav clickAtX:55.0 / 720.0 y:25.0 / 480.0];
  XCTAssertNotNil(nav.failure);

  [NSFileManager.defaultManager removeItemAtURL:disc.rootURL error:nil];
}

- (void)testNavigatorReportsMenuAndTitleState {
  auto disc = writeSyntheticDisc({}, jumpVtsTt(1), rsmCommand());
  NSError *error = nil;
  DVDNavigation *nav = [[DVDNavigation alloc] initWithURL:disc.rootURL error:&error];
  XCTAssertNotNil(nav, @"%@", error);
  XCTAssertTrue(nav.inMenu);
  XCTAssertEqual(nav.titleNumber, 0);
  XCTAssertFalse(nav.popupMenuAvailable);
  XCTAssertTrue([nav canPerformAction:HDMVMenuActionActivate]);
  XCTAssertTrue([nav canPerformAction:HDMVMenuActionRootMenu]);
  // The synthetic disc has no audio, sub-picture, angle or chapter menus.
  XCTAssertFalse([nav canPerformAction:HDMVMenuActionAudioMenu]);
  XCTAssertFalse([nav sendAction:HDMVMenuActionChapterMenu]);
  // Nothing to resume or go up to from the first menu.
  XCTAssertFalse([nav canPerformAction:HDMVMenuActionResume]);
  XCTAssertFalse([nav sendAction:HDMVMenuActionResume]);
  XCTAssertFalse([nav canPerformAction:HDMVMenuActionReturn]);
  // A menu clip has no timeline to search.
  XCTAssertFalse([nav isOperationAllowed:HDMVUserOperationTimeSearch]);

  [nav clickAtX:55.0 / 720.0 y:25.0 / 480.0];
  XCTAssertFalse(nav.inMenu);
  XCTAssertEqual(nav.titleNumber, 1);
  XCTAssertEqual(nav.chapterNumber, 1);
  XCTAssertTrue([nav isOperationAllowed:HDMVUserOperationTimeSearch]);
  XCTAssertTrue([nav isOperationAllowed:HDMVUserOperationNextChapter]);

  [NSFileManager.defaultManager removeItemAtURL:disc.rootURL error:nil];
}

- (void)testNavigatorResumeActionFromTitleMenu {
  auto disc = writeSyntheticDisc({}, jumpVtsTt(1), rsmCommand());
  NSError *error = nil;
  DVDNavigation *nav = [[DVDNavigation alloc] initWithURL:disc.rootURL error:&error];
  XCTAssertNotNil(nav, @"%@", error);
  [nav clickAtX:55.0 / 720.0 y:25.0 / 480.0];
  [nav advanceToTime:12.0];
  XCTAssertTrue([nav sendAction:HDMVMenuActionTopMenu]);
  XCTAssertTrue(nav.inMenu);
  XCTAssertTrue([nav canPerformAction:HDMVMenuActionResume]);
  NSInteger seekRevision = nav.seekRevision;
  XCTAssertTrue([nav sendAction:HDMVMenuActionResume]);
  XCTAssertNil(nav.failure);
  XCTAssertEqualObjects(nav.playlistID, @"Title 1");
  XCTAssertGreaterThan(nav.seekRevision, seekRevision);
  XCTAssertEqualWithAccuracy(nav.seekTime, 12.0, 0.001);
  // The resume point is used up.
  XCTAssertFalse([nav canPerformAction:HDMVMenuActionResume]);

  [NSFileManager.defaultManager removeItemAtURL:disc.rootURL error:nil];
}

- (void)testNavigatorNumericButtonEntry {
  auto disc = writeSyntheticDisc({}, jumpVtsTt(1), rsmCommand());
  NSError *error = nil;
  DVDNavigation *nav = [[DVDNavigation alloc] initWithURL:disc.rootURL error:&error];
  XCTAssertNotNil(nav, @"%@", error);
  XCTAssertFalse([nav selectButtonNumber:3]); // Only two buttons.
  XCTAssertTrue([nav selectButtonNumber:1]);
  XCTAssertNil(nav.failure);
  XCTAssertEqualObjects(nav.playlistID, @"Title 1");

  [NSFileManager.defaultManager removeItemAtURL:disc.rootURL error:nil];
}

- (void)testNavigatorChapterSearchAndStreams {
  auto disc = writeSyntheticDisc({}, jumpVtsTt(1), rsmCommand());
  NSError *error = nil;
  DVDNavigation *nav = [[DVDNavigation alloc] initWithURL:disc.rootURL error:&error];
  XCTAssertNotNil(nav, @"%@", error);
  // No chapter search from a menu.
  XCTAssertFalse([nav playChapter:1 operation:HDMVUserOperationChapterSearch]);
  [nav clickAtX:55.0 / 720.0 y:25.0 / 480.0];
  XCTAssertEqualObjects(nav.playlistID, @"Title 1");

  // Chapter 1 of the playing title seeks back to its start, even at 0.
  [nav advanceToTime:20.0];
  NSInteger seekRevision = nav.seekRevision;
  XCTAssertTrue([nav playChapter:1 operation:HDMVUserOperationPreviousChapter]);
  XCTAssertGreaterThan(nav.seekRevision, seekRevision);
  XCTAssertEqualWithAccuracy(nav.seekTime, 0.0, 0.001);
  // The title has a single chapter.
  XCTAssertFalse([nav playChapter:2 operation:HDMVUserOperationNextChapter]);

  // The PGC declares no audio streams; turning sub-pictures off is always possible.
  XCTAssertFalse([nav selectAudioPID:0x80]);
  XCTAssertTrue([nav selectSubtitlePID:-1]);
  XCTAssertEqual(nav.subtitlePID, -1);
  XCTAssertTrue([nav selectAngle:1]);
  XCTAssertFalse([nav selectAngle:10]);

  [NSFileManager.defaultManager removeItemAtURL:disc.rootURL error:nil];
}

- (void)testNavigatorHonoursMenuCallProhibition {
  // The title PGC prohibits title and root menu calls (UOPs 10 and 11) and
  // time/chapter search (UOP 5).
  auto disc = writeSyntheticDisc({}, jumpVtsTt(1), rsmCommand(), 0, 90000, 0, 0,
                                 (1u << 10) | (1u << 11) | (1u << 5));
  NSError *error = nil;
  DVDNavigation *nav = [[DVDNavigation alloc] initWithURL:disc.rootURL error:&error];
  XCTAssertNotNil(nav, @"%@", error);
  [nav clickAtX:55.0 / 720.0 y:25.0 / 480.0];
  XCTAssertEqualObjects(nav.playlistID, @"Title 1");
  XCTAssertFalse([nav canPerformAction:HDMVMenuActionTopMenu]);
  XCTAssertFalse([nav sendAction:HDMVMenuActionTopMenu]);
  XCTAssertFalse([nav sendAction:HDMVMenuActionRootMenu]);
  XCTAssertEqualObjects(nav.playlistID, @"Title 1");
  XCTAssertFalse([nav isOperationAllowed:HDMVUserOperationTimeSearch]);
  XCTAssertFalse([nav playChapter:1 operation:HDMVUserOperationChapterSearch]);

  [NSFileManager.defaultManager removeItemAtURL:disc.rootURL error:nil];
}

- (void)testStubbedButtonOpcodeFailsThroughNavigator {
  auto disc = writeSyntheticDisc({}, cmd({0xE0, 0x00, 0, 0, 0, 0, 0, 0}), rsmCommand());
  NSError *error = nil;
  DVDNavigation *nav = [[DVDNavigation alloc] initWithURL:disc.rootURL error:&error];
  XCTAssertNotNil(nav, @"%@", error);
  XCTAssertNil(nav.failure);

  [nav clickAtX:55.0 / 720.0 y:25.0 / 480.0];
  XCTAssertNotNil(nav.failure);
  XCTAssertEqualObjects(nav.playlistID, @"menu:1:0:3");

  [NSFileManager.defaultManager removeItemAtURL:disc.rootURL error:nil];
}

@end
