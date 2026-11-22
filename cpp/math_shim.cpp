// Exception-safe entry points around MicroTeX's C wrapper. MicroTeX reports LaTeX
// errors by throwing C++ exceptions, which must not cross into Zig: a typo in a
// formula should show the source in red, not crash the viewer.

#include "wrapper/cwrapper.h"

extern "C" {

void* mdview_math_init(unsigned long len, const unsigned char* data) {
  try {
    return microtex_init(len, data);
  } catch (...) {
    return nullptr;
  }
}

// `display`: display style (big operators, limits above/below) vs. text style.
void* mdview_math_parse(const char* tex, float text_size, unsigned int color, bool display) {
  try {
    return microtex_parseRender(
      tex, 1 << 20 /* no line breaking */, text_size, text_size / 3.f, color,
      false /* fillWidth */, true /* override style */, display ? 0u /* display */ : 2u /* text */
    );
  } catch (...) {
    return nullptr;
  }
}

void* mdview_math_drawing(void* render) {
  try {
    return microtex_getDrawingData(render, 0, 0);
  } catch (...) {
    return nullptr;
  }
}

void mdview_math_delete(void* render) {
  try {
    microtex_deleteRender(render);
  } catch (...) {
  }
}

}  // extern "C"
