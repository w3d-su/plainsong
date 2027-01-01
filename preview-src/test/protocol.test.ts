import { describe, expect, it } from "vitest";
import swift from "../../Packages/PreviewKit/Sources/PreviewKit/BridgeMessage.swift?raw";
import { MESSAGE_NAMES, PROTOCOL_VERSION } from "../src/bridge";

describe("bridge protocol", () => {
  it("agrees with the native protocol version", () => {
    const match = /^\s*public static let protocolVersion\s*=\s*(\d+)\s*$/m.exec(swift);
    expect(match).toBeTruthy();
    expect(PROTOCOL_VERSION).toBe(Number(match![1]));
  });

  it("keeps message names in Swift bridge order", () => {
    const body = /public enum BridgeMessageName\b[^{]*\{([^}]+)\}/.exec(swift);
    expect(body).toBeTruthy();
    const names = body![1]!
      .split("\n")
      .map((line) => line.trim())
      .filter((line) => line && !line.startsWith("//"))
      .map((line) => {
        const entry = /^case (\w+)(?:\s*=\s*"([^"]+)")?$/.exec(line);
        expect(entry, line).toBeTruthy();
        return entry![2] ?? entry![1];
      });
    expect(MESSAGE_NAMES).toEqual(names);
  });
});
