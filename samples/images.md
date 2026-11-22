# Images

A single image on its own line (PNG with transparency):

![A plate](images/plate.png)

Several images in one paragraph flow side by side and wrap:

![Tomato](images/tomato.png) ![Basil](images/basil.png) ![Lemon](images/lemon.png)

A wide image is scaled down to fit:

![Wide banner](images/wide.jpg)

A photo stored sideways with an EXIF orientation tag should appear upright (arrow pointing up):

![Rotated](images/rotated.jpg)

A clickable image (links to the other sample, so it stays in mdview):

[![Lemon, click me](images/lemon.png)](other.md)

## Fallbacks

A missing image:

![Chocolate cake](images/cake.jpg)

A remote image (not loaded; click opens it in the browser):

![CommonMark logo](https://commonmark.org/help/images/favicon.png)

An image in the middle of a sentence ![tiny](images/basil.png) stays as its alt text for now.

- Images work in list items too:

  ![Tomato in a list](images/tomato.png)

> And in quotes:
>
> ![Basil in a quote](images/basil.png)

## SVG

A logo with only a `viewBox` (shown at its 100 x 100 size) next to a diagram, in one row:

![Logo](images/logo.svg) ![Wide bar diagram](images/fractions.svg)

A diagram with width/height, gradients, strokes and dashes:

![Fractions](images/fractions.svg)

Direct2D's SVG renderer doesn't draw `<text>`: the label below is missing, the shapes are drawn.
(Export text as paths, e.g. `dvisvgm --no-fonts` for TikZ, to keep labels.)

![Labelled](images/labelled.svg)
