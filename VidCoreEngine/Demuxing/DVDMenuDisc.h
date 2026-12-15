// Clean-room DVD disc access: folder, UDF (libudfread) and ISO-9660 images, following
// DVDVideo.mm's patterns. See docs/clean-room-dvd-navigation.md.
#pragma once

#import <Foundation/Foundation.h>

#import "DVDMenuFormat.h"

#include <memory>
#include <optional>
#include <vector>

namespace vidcore::dvdmenu {

struct VideoFormat {
  int width = 720;
  int height = 480;
  int aspectCode = 0; // 0 = 4:3, 3 = 16:9.
};

class Disc {
public:
  static std::unique_ptr<Disc> open(NSURL *url);
  Disc();
  ~Disc();

  Disc(const Disc &) = delete;
  Disc &operator=(const Disc &) = delete;

  // IFO bytes for a titleset (0 = VIDEO_TS.IFO). Empty when absent.
  const std::vector<uint8_t> &ifo(int vts);
  bool readMenuSector(int vts, uint32_t sector, uint8_t *outSector);
  uint32_t menuSectorCount(int vts);

  std::optional<Pgc> firstPlayPgc();
  std::optional<Pgc> vmgMenuPgc(int menuType);
  std::optional<Pgc> vtsMenuPgc(int vts, int menuType);
  std::optional<Pgc> vtsTitleEntryPgc(int vts, int vtsTtn);
  std::optional<Pgc> vtsPgc(int vts, int pgcn);
  std::optional<Pgc> vmgPgc(int pgcn);
  std::optional<Pgc> vtsMenuPgcByNumber(int vts, int pgcn);
  bool vtsPtt(int vts, int vtsTtn, int pttn, int &pgcn, int &pgn);
  bool globalTitleLocation(int globalTtn, int &vts, int &vtsTtn);
  bool menuCellAddress(bool vmgDomain, int vts, uint16_t vobId, uint8_t cellId,
                       uint32_t &firstSector, uint32_t &lastSector);

  VideoFormat menuVideoFormat(int vts);
  VideoFormat titleVideoFormat(int vts);
  int menuAudioCoding(int vts);                // -1 = none.
  int titleAudioCoding(int vts, int physical); // -1 = none.

private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

} // namespace vidcore::dvdmenu
