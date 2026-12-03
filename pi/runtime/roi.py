import zlib

import cv2
import numpy as np

cv2.setNumThreads(1)
WIDTH, HEIGHT = 640, 480
THRESHOLD, MINIMUM, LINE, MARGIN, EDGE_DELTA = 32, 100, 8, 16, 96
COUNT_MAX = (1 << 19) - 1


def _luma_table():

    w = np.arange(65536, dtype=np.uint32)
    r, g, b = w >> 11, (w >> 5) & 63, w & 31
    r, g, b = (r << 3) | (r >> 2), (g << 2) | (g >> 4), (b << 3) | (b >> 2)
    return ((77*r + 150*g + 29*b) >> 8).astype(np.uint8)


LUMA = _luma_table()

_LUMA_SWAPPED = LUMA[((np.arange(65536) & 0xff) << 8) | (np.arange(65536) >> 8)]


def luma(raw):

    return _LUMA_SWAPPED[np.frombuffer(raw, dtype='<u2')].reshape(HEIGHT, WIDTH)


def background(raws):

    if len(raws) != 4:
        raise ValueError('Calibration needs exactly four frames')
    total = sum(luma(raw).astype(np.uint16) for raw in raws)
    bg = ((total + 2) >> 2).astype(np.uint8)
    return bg, f'{zlib.crc32(bg.tobytes()):08x}'


def _result(count, shift, raw_box, box, fallback, rows, cols, clamped):
    return dict(foreground_count=count, brightness_shift=shift,
                raw_bbox=list(raw_box) if raw_box else None, candidate_bbox=list(clamped) if clamped else None,
                projection_fallback=fallback, qualified_rows=rows, qualified_columns=cols,
                roi_valid=clamped is not None, edge_clamp_changed=clamped != box)


def _median_shift(delta):


    cum = np.cumsum(np.bincount((delta + 255).ravel(), minlength=511))
    n = delta.size
    lower = int(np.searchsorted(cum, (n-1)//2 + 1)) - 255
    upper = int(np.searchsorted(cum, n//2 + 1)) - 255
    central = lower + upper
    return (abs(central)//2) * (-1 if central < 0 else 1)


def _clamp(box, raw_box, edge_rows, edge_cols):

    if box is None or not edge_rows.size or not edge_cols.size:
        return box
    a, b, c, d = int(edge_cols[0]), int(edge_rows[0]), int(edge_cols[-1]), int(edge_rows[-1])
    rx0, ry0, rx1, ry1 = raw_box
    p = (0 if rx0 <= 1 else max(0, a-MARGIN), 0 if ry0 <= 1 else max(0, b-MARGIN),
         WIDTH-1 if rx1 >= WIDTH-2 else min(WIDTH-1, c+MARGIN), HEIGHT-1 if ry1 >= HEIGHT-2 else min(HEIGHT-1, d+MARGIN))
    cut = (max(box[0], p[0]), max(box[1], p[1]), min(box[2], p[2]), min(box[3], p[3]))
    return cut if cut[0] <= cut[2] and cut[1] <= cut[3] else box


def _bounds(rows, cols):
    ys, xs = np.flatnonzero(rows), np.flatnonzero(cols)
    return int(xs[0]), int(ys[0]), int(xs[-1]), int(ys[-1])


def reference(raw, bg):

    w = np.frombuffer(raw, dtype='>u2').reshape(HEIGHT, WIDTH).astype(np.int32)
    r, g, bl = w >> 11, (w >> 5) & 63, w & 31
    current = ((77*((r << 3) | (r >> 2)) + 150*((g << 2) | (g >> 4)) + 29*((bl << 3) | (bl >> 2))) >> 8).astype(np.int16)
    b = bg.astype(np.int16)
    delta = current - b
    shift = _median_shift(delta)
    changed = np.abs(delta - shift) >= THRESHOLD
    mask = np.zeros((HEIGHT, WIDTH), bool)
    mask[1:-1, 1:-1] = np.logical_and.reduce([changed[dy:dy+HEIGHT-2, dx:dx+WIDTH-2]
                                              for dy in range(3) for dx in range(3)])
    rows, cols = mask.sum(axis=1), mask.sum(axis=0)
    count = min(int(mask.sum()), COUNT_MAX)
    raw_box = _bounds(rows, cols) if count >= MINIMUM else None
    qrows, qcols = rows >= LINE, cols >= LINE
    box, fallback = raw_box, False
    if raw_box is not None:
        if qrows.any() and qcols.any():
            box = _bounds(qrows, qcols)
        else:
            fallback = True
        x0, y0, x1, y1 = box
        box = (max(0, x0-MARGIN), max(0, y0-MARGIN), min(WIDTH-1, x1+MARGIN), min(HEIGHT-1, y1+MARGIN))

    def sobel(a):
        gx = a[:-2, 2:] + 2*a[1:-1, 2:] + a[2:, 2:] - a[:-2, :-2] - 2*a[1:-1, :-2] - a[2:, :-2]
        gy = a[2:, :-2] + 2*a[2:, 1:-1] + a[2:, 2:] - a[:-2, :-2] - 2*a[:-2, 1:-1] - a[:-2, 2:]
        return np.abs(gx) + np.abs(gy)
    edges = np.zeros((HEIGHT, WIDTH), bool)
    edges[1:-1, 1:-1] = np.abs(sobel(current) - sobel(b)) >= EDGE_DELTA
    clamped = _clamp(box, raw_box, np.flatnonzero(edges.sum(axis=1) >= LINE), np.flatnonzero(edges.sum(axis=0) >= LINE))
    return _result(count, shift, raw_box, box, fallback, int(qrows.sum()), int(qcols.sum()), clamped)


_KERNEL = np.ones((3, 3), np.uint8)


def _magnitude(u8):
    gx = cv2.Sobel(u8, cv2.CV_16S, 1, 0, ksize=3, borderType=cv2.BORDER_REPLICATE)
    gy = cv2.Sobel(u8, cv2.CV_16S, 0, 1, ksize=3, borderType=cv2.BORDER_REPLICATE)
    return np.abs(gx) + np.abs(gy)


class FastROI:

    def __init__(self, bg):
        self.bg16 = bg.astype(np.int16)
        self.bg_edge = _magnitude(bg)[1:-1, 1:-1]

    def __call__(self, raw):
        cur = luma(raw)
        delta = cur.astype(np.int16) - self.bg16
        shift = _median_shift(delta)
        changed = (np.abs(delta - shift) >= THRESHOLD).view(np.uint8)
        mask = cv2.erode(changed, _KERNEL, borderType=cv2.BORDER_CONSTANT, borderValue=0)
        rows = cv2.reduce(mask, 1, cv2.REDUCE_SUM, dtype=cv2.CV_32S).ravel()
        cols = cv2.reduce(mask, 0, cv2.REDUCE_SUM, dtype=cv2.CV_32S).ravel()
        count = min(int(rows.sum()), COUNT_MAX)
        raw_box = _bounds(rows, cols) if count >= MINIMUM else None
        qrows, qcols = rows >= LINE, cols >= LINE
        box, fallback = raw_box, False
        if raw_box is not None:
            if qrows.any() and qcols.any():
                box = _bounds(qrows, qcols)
            else:
                fallback = True
            x0, y0, x1, y1 = box
            box = (max(0, x0-MARGIN), max(0, y0-MARGIN), min(WIDTH-1, x1+MARGIN), min(HEIGHT-1, y1+MARGIN))
        clamped = box
        if box is not None:
            edges = (np.abs(_magnitude(cur)[1:-1, 1:-1] - self.bg_edge) >= EDGE_DELTA).view(np.uint8)
            er = np.flatnonzero(cv2.reduce(edges, 1, cv2.REDUCE_SUM, dtype=cv2.CV_32S).ravel() >= LINE) + 1
            ec = np.flatnonzero(cv2.reduce(edges, 0, cv2.REDUCE_SUM, dtype=cv2.CV_32S).ravel() >= LINE) + 1
            clamped = _clamp(box, raw_box, er, ec)
        return _result(count, shift, raw_box, box, fallback, int(qrows.sum()), int(qcols.sum()), clamped)
