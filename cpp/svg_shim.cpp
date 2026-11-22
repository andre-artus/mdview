// C entry point for lunasvg (C++): render SVG data to premultiplied BGRA pixels. Nothing may
// throw across into Zig, so everything is caught; failures just return false.

#include <cstring>

#include "lunasvg.h"

extern "C" {

// `out` receives width * height * 4 bytes, rows packed (stride = width * 4). lunasvg's
// ARGB32 premultiplied is BGRA in memory, which is what Direct2D's bitmaps use.
bool mdview_svg_render(const char* data, size_t len, int width, int height, unsigned char* out) {
  try {
    auto doc = lunasvg::Document::loadFromData(data, len);
    if (!doc) return false;
    auto bitmap = doc->renderToBitmap(width, height);
    if (bitmap.isNull() || bitmap.width() != width || bitmap.height() != height) return false;
    const unsigned char* src = bitmap.data();
    for (int y = 0; y < height; ++y) {
      std::memcpy(out + static_cast<size_t>(y) * width * 4, src + static_cast<size_t>(y) * bitmap.stride(), static_cast<size_t>(width) * 4);
    }
    return true;
  } catch (...) {
    return false;
  }
}

}  // extern "C"
