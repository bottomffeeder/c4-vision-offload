import struct
import zlib

FULL_BYTES = 614528
FULL_PAYLOAD = 614400
FULL_BOX = [0, 0, 639, 479]
MODES = {'VERIFY': 0, 'CROP_SKIP': 1, 'FULL': 3}
KINDS = {1: 'FULL', 2: 'CROP', 3: 'EMPTY', 15: 'FULL'}
CLOCK_HZ = 50_000_000

ROI_FIELDS = ('foreground_count', 'brightness_shift', 'raw_bbox', 'candidate_bbox', 'projection_fallback',
              'qualified_rows', 'qualified_columns', 'roi_valid', 'edge_clamp_changed')


def total_bytes(header):

    return int.from_bytes(header[24:28], 'big')


def decode(packet):

    magic, _, _, kind, _, width, height, count, fid, capture, total = struct.unpack('>4sBBBBHHIIII', packet[:28])
    if len(packet) != total:
        raise ValueError('Packet length differs from its header')
    r, end = packet[-96:-32], packet[-32:]
    flags, diag = r[5], int.from_bytes(r[58:60], 'big')
    found = bool(flags & 8)
    raw_box, box = list(struct.unpack('>4H', r[30:38])), list(struct.unpack('>4H', r[38:46]))
    shift, rows, columns = struct.unpack('>hHH', r[24:30])
    tail, median = struct.unpack('>II', r[46:54])
    m = dict(frame_id=fid, protocol=magic.decode(), kind=KINDS[kind], width=width, height=height,
             payload_bytes=count, packet_bytes=total, capture_cycles=capture,
             period_cycles=int.from_bytes(end[20:24], 'big'), raw_crc32=end[12:16].hex(),
             fpga_latency_cycles=int.from_bytes(end[16:20], 'big'),
             calibration=fid <= 4, background_crc32=r[12:16].hex(),
             roi_not_computed=bool(flags & 64), roi_valid=found, projection_fallback=bool(flags & 16),
             edge_clamp_changed=bool(flags & 128), foreground_count=int.from_bytes(r[20:24], 'big'),
             brightness_shift=shift, qualified_rows=rows, qualified_columns=columns,
             raw_bbox=raw_box if found else None, candidate_bbox=box if found else None,
             processing_cycles=tail, processing_seconds=tail/CLOCK_HZ, median_cycles=median,
             speculative_hit=bool(diag & 0x8000), speculative_fallback=bool(diag & 0x4000),
             predictor_valid=bool(diag & 0x2000), selected_lane=(diag >> 10) & 7, lane_count=(diag >> 7) & 7,
             fifo_hw_bucket=diag & 127)

    m['box'] = ((raw_box if m['projection_fallback'] else box) if m['kind'] == 'CROP'
                else FULL_BOX[:] if m['kind'] == 'FULL' else None)
    return packet[32:32+count], m


def check(packet, mode):

    if len(packet) < 128 or zlib.crc32(packet[:28]) != int.from_bytes(packet[28:32], 'big'):
        raise ValueError('Header CRC')
    magic, version, fmt, kind, size, width, height, count, fid, capture, total = struct.unpack(
        '>4sBBBBHHIIII', packet[:28])
    r, end = packet[-96:-32], packet[-32:]
    if (fmt, size) != (1, 32) or not fid or not capture or len(packet) != total:
        raise ValueError('Header fields')
    if magic == b'PFR4':
        if (version, kind, width, height, count, total) != (4, 15, 640, 480, FULL_PAYLOAD, FULL_BYTES):
            raise ValueError('PFR4 geometry')
    elif (magic != b'PFR5' or version != 5 or kind not in (1, 2, 3) or count != width*height*2
          or total != 128+count+(-count % 32) or any(packet[32+count:-96])):
        raise ValueError('PFR5 geometry or padding')
    if (zlib.crc32(r[:60]) != int.from_bytes(r[60:], 'big') or r[:5] != b'ROI2\x02'
            or int.from_bytes(r[8:12], 'big') != fid or int.from_bytes(r[54:58], 'big') != 5):
        raise ValueError('ROI2 record')
    if (zlib.crc32(end[:28]) != int.from_bytes(end[28:], 'big') or end[:4] != b'END1'
            or int.from_bytes(end[4:8], 'big') != fid or int.from_bytes(end[8:12], 'big') != width*height
            or int.from_bytes(end[12:16], 'big') != zlib.crc32(packet[32:32+count])
            or int.from_bytes(end[24:28], 'big') != total):
        raise ValueError('END1 trailer or payload CRC')
    payload, m = decode(packet)
    if m['kind'] == 'CROP' and (width, height) != (m['box'][2]-m['box'][0]+1, m['box'][3]-m['box'][1]+1):
        raise ValueError('CROP size differs from its ROI2 box')
    if (magic == b'PFR4') != (mode == 'FULL' or m['protocol'] == 'PFR4' and mode == 'VERIFY'):
        raise ValueError('Packet family differs from MODE')
    return payload, m


def verify_pair(crop_packet, full_packet, crop, full, a, b):

    if (a['protocol'], b['protocol']) != ('PFR5', 'PFR4') or a['frame_id'] != b['frame_id']:
        raise ValueError('VERIFY needs PFR5 then PFR4 of one frame')
    if (crop_packet[-96:-32] != full_packet[-96:-32] or a['capture_cycles'] != b['capture_cycles']
            or a['period_cycles'] != b['period_cycles']):
        raise ValueError(f'VERIFY frame {a["frame_id"]}: ROI2 or capture timing differs between the two packets')
    if a['kind'] == 'FULL':
        expected = full
    else:
        x0, y0, x1, y1 = a['box']
        expected = b''.join(full[2*(y*640+x0):2*(y*640+x1+1)] for y in range(y0, y1+1))
    if crop != expected:
        raise ValueError(f'VERIFY frame {a["frame_id"]}: crop pixels differ from the same frame in full')
    return len(crop)
