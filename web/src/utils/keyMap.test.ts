import { describe, expect, it } from 'vitest';
import { BROWSER_CODE_TO_MAC_VK, resolveMacKeyCode } from './keyMap';

describe('keyMap', () => {
  it('maps core macOS virtual keycodes accurately', () => {
    expect(BROWSER_CODE_TO_MAC_VK.KeyA).toBe(0x00);
    expect(BROWSER_CODE_TO_MAC_VK.Enter).toBe(0x24);
    expect(BROWSER_CODE_TO_MAC_VK.Escape).toBe(0x35);
    expect(BROWSER_CODE_TO_MAC_VK.F4).toBe(0x76);
    expect(BROWSER_CODE_TO_MAC_VK.ArrowUp).toBe(0x7e);
  });

  it('maps ControlLeft to MetaLeft when mapCtrlToCmd is enabled', () => {
    expect(resolveMacKeyCode('ControlLeft', true)).toBe(0x37);
    expect(resolveMacKeyCode('ControlLeft', false)).toBe(0x3b);
  });
});
