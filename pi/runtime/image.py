import json
import math
import os
from pathlib import Path

import numpy as np

ROTATIONS = (0, 90, 180, 270)


def _rgb_table():

    w = np.arange(65536, dtype=np.uint32)
    w = ((w & 0xff) << 8) | (w >> 8)
    r, g, b = w >> 11, (w >> 5) & 63, w & 31
    return np.stack([(r << 3) | (r >> 2), (g << 2) | (g >> 4), (b << 3) | (b >> 2)], axis=1).astype(np.uint8)


RGB = _rgb_table()


def rgb(raw, width, height):

    if len(raw) != width*height*2 or not raw:
        raise ValueError('Payload size differs from its geometry')
    return RGB[np.frombuffer(raw, dtype='<u2')].reshape(height, width, 3)


def rotate(image, rotation):

    if rotation not in ROTATIONS:
        raise ValueError('Rotation must be 0, 90, 180 or 270')
    return np.ascontiguousarray(np.rot90(image, k=-rotation//90)) if rotation else image


def rotated_size(width, height, rotation):
    return (height, width) if rotation in (90, 270) else (width, height)


def rotate_box(box, width, height, rotation):

    a, b, c, d = (float(v) for v in box)
    if not all(map(math.isfinite, (a, b, c, d))) or not (0 <= a <= c <= width and 0 <= b <= d <= height):
        raise ValueError('Box outside its image')
    return {0: [a, b, c, d], 90: [height-d, a, height-b, c],
            180: [width-c, height-d, width-a, height-b], 270: [b, width-c, d, width-a]}[rotation]


def detection_spaces(inference_box, source_box, rotation):

    x0, y0, x1, y1 = source_box
    w, h = rotated_size(x1-x0+1, y1-y0+1, rotation)
    local = rotate_box(inference_box, w, h, (360-rotation) % 360)
    sensor = [local[0]+x0, local[1]+y0, local[2]+x0, local[3]+y0]
    return dict(inference_xyxy=list(inference_box), crop_xyxy=local, xyxy=sensor,
                display_xyxy=rotate_box(sensor, 640, 480, rotation))


def save_png(path, raw, metadata, rotation):

    import cv2
    path = Path(path)
    image = np.ascontiguousarray(rotate(rgb(raw, metadata['width'], metadata['height'])[:, :, ::-1], rotation))
    ok, encoded = cv2.imencode('.png', image)
    if not ok:
        raise ValueError('PNG encoding failed')
    with path.open('xb') as stream:
        stream.write(encoded.tobytes())
    info = dict(frame_id=metadata['frame_id'], kind=metadata['kind'], sensor_box=metadata['box'],
                payload_crc32=metadata['raw_crc32'], rotation=rotation)
    with path.with_suffix('.json').open('x') as stream:
        json.dump(info, stream)
    return info


def replace_png(path, raw, metadata, rotation):

    path = Path(path)
    temporary = path.with_name('.'+path.name)
    for name in (temporary, temporary.with_suffix('.json')):
        name.unlink(missing_ok=True)
    save_png(temporary, raw, metadata, rotation)
    os.replace(temporary.with_suffix('.json'), path.with_suffix('.json'))
    os.replace(temporary, path)
