import { describe, expect, it } from 'vitest';
import { BINARY_INPUT } from '../types/protocol';
import {
  decodePong,
  encodeMouseButton,
  encodeMouseMoveAbs,
  encodeMouseMoveRel,
  encodePing,
  encodeWheel,
} from './binaryInput';

describe('binaryInput encoding', () => {
  it('encodes normalized absolute mouse move clamped to 0..1', () => {
    const buf = encodeMouseMoveAbs(1.5, -0.25, 1);
    const view = new DataView(buf);
    expect(buf.byteLength).toBe(10);
    expect(view.getUint8(0)).toBe(BINARY_INPUT.MOUSE_MOVE_ABS);
    expect(view.getUint8(1)).toBe(1);
    expect(view.getFloat32(2, true)).toBeCloseTo(1.0);
    expect(view.getFloat32(6, true)).toBeCloseTo(0.0);
  });

  it('encodes relative mouse move deltas', () => {
    const buf = encodeMouseMoveRel(-12.5, 4.25, 2);
    const view = new DataView(buf);
    expect(buf.byteLength).toBe(10);
    expect(view.getUint8(0)).toBe(BINARY_INPUT.MOUSE_MOVE_REL);
    expect(view.getUint8(1)).toBe(2);
    expect(view.getFloat32(2, true)).toBeCloseTo(-12.5);
    expect(view.getFloat32(6, true)).toBeCloseTo(4.25);
  });

  it('encodes mouse button down/up', () => {
    const buf = encodeMouseButton(2, true, 0.5, 0.25);
    const view = new DataView(buf);
    expect(buf.byteLength).toBe(11);
    expect(view.getUint8(0)).toBe(BINARY_INPUT.MOUSE_BUTTON);
    expect(view.getUint8(1)).toBe(2);
    expect(view.getUint8(2)).toBe(1);
    expect(view.getFloat32(3, true)).toBeCloseTo(0.5);
    expect(view.getFloat32(7, true)).toBeCloseTo(0.25);
  });

  it('encodes wheel delta and pixel flag', () => {
    const buf = encodeWheel(-4.5, 18.5, true);
    const view = new DataView(buf);
    expect(buf.byteLength).toBe(10);
    expect(view.getUint8(0)).toBe(BINARY_INPUT.WHEEL);
    expect(view.getUint8(1)).toBe(1);
    expect(view.getFloat32(2, true)).toBeCloseTo(-4.5);
    expect(view.getFloat32(6, true)).toBeCloseTo(18.5);
  });

  it('encodes ping and decodes pong telemetry', () => {
    const ping = encodePing(42, 123456);
    const pView = new DataView(ping);
    expect(pView.getUint8(0)).toBe(BINARY_INPUT.PING);
    expect(pView.getUint32(1, true)).toBe(42);
    expect(pView.getUint32(5, true)).toBe(123456);

    const pongBuf = new ArrayBuffer(13);
    const v = new DataView(pongBuf);
    v.setUint8(0, BINARY_INPUT.PONG);
    v.setUint32(1, 42, true);
    v.setUint32(5, 123456, true);
    v.setUint16(9, 43, true); // 4.3 ms
    v.setUint16(11, 599, true); // 59.9 fps

    const decoded = decodePong(pongBuf);
    expect(decoded).toEqual({
      seq: 42,
      clientTsMs: 123456,
      hostEncodeMs: 4.3,
      captureFps: 59.9,
    });
  });
});
