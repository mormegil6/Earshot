// The channel count of the programme, from the Opus stream's own header in its
// init segment: the dOps box in MP4, the OpusHead in WebM. The manifest cannot
// give it. The value of AudioChannelConfiguration is the code of a loudspeaker
// layout (ISO/IEC 23003-3), where 16 means 5.1.4, and ambisonics has no code,
// so the packagers here leave the element out.

function find(bytes, word, from = 0) {
  const codes = Array.from(word, (c) => c.charCodeAt(0));
  for (let i = from; i + codes.length <= bytes.length; i += 1) {
    if (codes.every((code, j) => bytes[i + j] === code)) {
      return i;
    }
  }
  return -1;
}

// The count an init segment gives, 0 when it has no Opus header.
export function opusChannels(bytes) {
  // the box type is followed by version 0 and the count
  let at = find(bytes, "dOps");
  while (at >= 0) {
    if (bytes[at + 4] === 0 && bytes[at + 5] > 0) {
      return bytes[at + 5];
    }
    at = find(bytes, "dOps", at + 1);
  }
  // the magic is followed by the version and the count (RFC 7845)
  at = find(bytes, "OpusHead");
  return at >= 0 ? bytes[at + 9] || 0 : 0;
}

// The Opus set of a Period as dash.js parses it, the widest by bandwidth: the
// silent stereo track beside the programme is Opus too in WebM output.
export function programmeRepresentation(period) {
  return period.AdaptationSet_asArray.flatMap(
    (set) => set.Representation_asArray
  )
    .filter((rep) => /^opus/i.test(rep.codecs || ""))
    .sort((a, b) => b.bandwidth - a.bandwidth)[0];
}

// The address of a Representation's init segment.
export function initUrl(rep, manifestUrl) {
  const name = rep.SegmentTemplate.initialization
    .replace(/\$RepresentationID\$/g, rep.id)
    .replace(/\$Bandwidth\$/g, rep.bandwidth);
  return new URL(name, manifestUrl).href;
}

async function fetchChannels(address) {
  const response = await fetch(address);
  const channels = response.ok
    ? opusChannels(new Uint8Array(await response.arrayBuffer()))
    : 0;
  if (!channels) {
    throw new Error("the channel count could not be read from the stream");
  }
  return channels;
}

// Returns a function that gives the programme's channel count for a manifest.
// A live manifest is loaded again every few seconds, so the header is fetched
// only when it can have changed: a new address, or a new show at the old one
// (another start time). When that fetch fails, a count already read from the
// same manifest address stays.
export function programmeChannelsReader() {
  let last = null;
  return async (period, manifestUrl, startTime) => {
    const rep = programmeRepresentation(period);
    if (!rep) {
      throw new Error("the manifest has no Opus track");
    }
    const key = `${Number(startTime)} ${initUrl(rep, manifestUrl)}`;
    if (last && last.key === key) {
      return last.channels;
    }
    try {
      const channels = await fetchChannels(initUrl(rep, manifestUrl));
      last = { key, manifestUrl, channels };
      return channels;
    } catch (err) {
      if (last && last.manifestUrl === manifestUrl) {
        return last.channels;
      }
      throw err;
    }
  };
}
