import { expect, test } from "vitest";

import { initUrl, opusChannels, programmeRepresentation } from "./opusChannels";

const bytes = (...parts) =>
  Uint8Array.from(
    parts.flatMap((p) =>
      typeof p === "string" ? Array.from(p, (c) => c.charCodeAt(0)) : p
    )
  );

test("reads the count from dOps in MP4 and OpusHead in WebM", () => {
  expect(opusChannels(bytes([0, 0, 0, 37], "dOps", [0, 16, 1, 56]))).toBe(16);
  expect(opusChannels(bytes("xx OpusHead", [1, 4, 56, 1]))).toBe(4);
  expect(opusChannels(bytes("ftypiso6"))).toBe(0);
});

test("finds the programme without AudioChannelConfiguration, past a stereo Opus track", () => {
  const period = {
    AdaptationSet_asArray: [
      { Representation_asArray: [{ id: "0", codecs: "vp09", bandwidth: 9e6 }] },
      {
        Representation_asArray: [{ id: "2", codecs: "opus", bandwidth: 8000 }],
      },
      { Representation_asArray: [{ id: "1", codecs: "Opus", bandwidth: 1e6 }] },
    ],
  };
  expect(programmeRepresentation(period).id).toBe("1");
});

test("fills in the init segment's name", () => {
  const rep = {
    id: "1",
    bandwidth: 1536000,
    SegmentTemplate: {
      initialization: "run0002-init-stream$RepresentationID$.mp4",
    },
  };
  expect(initUrl(rep, "http://h:8081/dash/live.mpd")).toBe(
    "http://h:8081/dash/run0002-init-stream1.mp4"
  );
});
