## Under the hood: drawn on the GPU

The map and the page headers are drawn by Desktop's own Metal renderer. It stops while its window is in the background or
covered, and holds still with Reduce Motion, in Low Power Mode and on a Mac that runs hot.
