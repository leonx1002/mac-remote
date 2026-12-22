import { BINARY_INPUT } from '../types/protocol';

export function encodeMouseMoveAbs(xNorm: number, yNorm: number, buttonsMask = 0): ArrayBuffer {
  const buf = new ArrayBuffer(10);
  const view = new DataView(buf);
  view.setUint8(0, BINARY_INPUT.MOUSE_MOVE_ABS);
  view.setUint8(1, buttonsMask & 0xff);
  view.setFloat32(2, clamp01(xNorm), true);
  view.setFloat32(6, clamp01(yNorm), true);
  return buf;
}

export function encodeMouseMoveRel(dx: number, dy: number, buttonsMask = 0): ArrayBuffer {
  const buf = new ArrayBuffer(10);
  const view = new DataView(buf);
  view.setUint8(0, BINARY_INPUT.MOUSE_MOVE_REL);
  view.setUint8(1, buttonsMask & 0xff);
  view.setFloat32(2, dx, true);
  view.setFloat32(6, dy, true);
  return buf;
}

export function encodeMouseButton(
  button: number,
  down: boolean,
  xNorm: number,
  yNorm: number
): ArrayBuffer {
  const buf = new ArrayBuffer(11);
  const view = new DataView(buf);
  view.setUint8(0, BINARY_INPUT.MOUSE_BUTTON);
  view.setUint8(1, button & 0xff);
  view.setUint8(2, down ? 1 : 0);
  view.setFloat32(3, clamp01(xNorm), true);
  view.setFloat32(7, clamp01(yNorm), true);
  return buf;
}

export function encodeWheel(dx: number, dy: number, isPixel: boolean): ArrayBuffer {
  const buf = new ArrayBuffer(10);
  const view = new DataView(buf);
  view.setUint8(0, BINARY_INPUT.WHEEL);
  view.setUint8(1, isPixel ? 1 : 0);
  view.setFloat32(2, dx, true);
  view.setFloat32(6, dy, true);
  return buf;
}

export function encodePing(seq: number, clientTsMs: number): ArrayBuffer {
  const buf = new ArrayBuffer(9);
  const view = new DataView(buf);
  view.setUint8(0, BINARY_INPUT.PING);
  view.setUint32(1, seq >>> 0, true);
  view.setUint32(5, clientTsMs >>> 0, true);
  return buf;
}

export interface PongPacket {
  seq: number;
  clientTsMs: number;
  hostEncodeMs: number;
  captureFps: number;
}

export function decodePong(data: ArrayBuffer): PongPacket | null {
  if (data.byteLength < 13) return null;
  const view = new DataView(data);
  if (view.getUint8(0) !== BINARY_INPUT.PONG) return null;
  return {
    seq: view.getUint32(1, true),
    clientTsMs: view.getUint32(5, true),
    hostEncodeMs: view.getUint16(9, true) / 10,
    captureFps: view.getUint16(11, true) / 10,
  };
}

function clamp01(v: number): number {
  if (Number.isNaN(v)) return 0;
  return v < 0 ? 0 : v > 1 ? 1 : v;
}
