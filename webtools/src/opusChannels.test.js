import { afterEach, expect, test, vi } from "vitest";

import {
  initUrl,
  opusChannels,
  programmeChannelsReader,
  programmeRepresentation,
} from "./opusChannels";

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

afterEach(() => vi.unstubAllGlobals());

const live = (name) => ({
  AdaptationSet_asArray: [
    {
      Representation_asArray: [
        {
          id: "1",
          codecs: "Opus",
          bandwidth: 1e6,
          SegmentTemplate: { initialization: name },
        },
      ],
    },
  ],
});
const MPD = "http://h/dash/live.mpd";
const answer = (count) => ({
  ok: count > 0,
  arrayBuffer: async () => bytes("dOps", [0, count]).buffer,
});

test("a refreshed manifest does not fetch the header again, a new show does", async () => {
  const get = vi.fn().mockResolvedValueOnce(answer(16));
  vi.stubGlobal("fetch", get);
  const read = programmeChannelsReader();
  expect(await read(live("init.m4s"), MPD, new Date(1000))).toBe(16);
  expect(await read(live("init.m4s"), MPD, new Date(1000))).toBe(16);
  expect(get).toHaveBeenCalledTimes(1);
  get.mockResolvedValueOnce(answer(4));
  expect(await read(live("init.m4s"), MPD, new Date(2000))).toBe(4);
});

test("a failed fetch keeps the count of the same stream, and is an error without one", async () => {
  const get = vi.fn().mockResolvedValue(answer(0));
  vi.stubGlobal("fetch", get);
  const read = programmeChannelsReader();
  await expect(read(live("a.mp4"), MPD, 1)).rejects.toThrow("channel count");
  get.mockResolvedValueOnce(answer(16));
  expect(await read(live("a.mp4"), MPD, 1)).toBe(16);
  expect(await read(live("b.mp4"), MPD, 1)).toBe(16);
  await expect(read(live("b.mp4"), "http://h/other.mpd", 1)).rejects.toThrow();
});
