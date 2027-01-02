import React from "react";
import { withRouter } from "react-router-dom";
import PropTypes from "prop-types";

import dashjs from "dashjs";

import Divider from "@material-ui/core/Divider";
import Typography from "@material-ui/core/Typography";
import history from "./history";

import DashSettings from "./DashSettings";
import DashStreamInfo from "./DashStreamInfo";
import GainSliderBox from "./GainSliderBox";
import { programmeChannelsReader } from "./opusChannels";
import { Video, videoPlayer } from "./Video";
import VideoInfo from "./VideoInfo";

const POLLING_INTERVAL = 1000;
const SHOW_CHECK_INTERVAL = 4000;
const WARMING_UP =
  "Waiting for the stream to warm up (this may take up to a minute)...";
const STABLE_BUFFER_TIME = 20;
const BUFFER_TIME_AT_TOP_QUALITY = 20;

// this is a ridiciulously high number as there is some issue
// with empty segmentTimelines with fresh livestreams.
//
// TODO: fix, but probably is an rtmp-nginx issue
const MANIFEST_LOAD_RETRY_INTERVAL = 50000;

// dash.js 4 settings: the delay and buffer options sit in groups of their own,
// and low-latency mode follows the manifest instead of a switch
const DEFAULT_CLIENT_SETTINGS = {
  streaming: {
    delay: {
      useSuggestedPresentationDelay: false,
    },
    buffer: {
      stableBufferTime: STABLE_BUFFER_TIME,
      bufferTimeAtTopQualityLongForm: BUFFER_TIME_AT_TOP_QUALITY,
    },
    retryIntervals: {
      MPD: MANIFEST_LOAD_RETRY_INTERVAL,
    },
    retryAttempts: {
      MPD: 3,
    },
  },
};

const DEFAULT_STATE = {
  isLoading: true,
  audioBufferLevel: null,
  audioBitRate: null,
  availabilityStartTime: null,
  dashProfiles: null,
  ended: false,
  liveLatency: null,
  minUpdatePeriod: null,
  numChannels: null,
  suggestedPresentationDelay: null,
  urlLoaded: false,
  videoAdaptationSets: null,
};

class DashPlayer extends React.Component {
  constructor(props) {
    super(props);
    this.state = DEFAULT_STATE;
  }

  componentDidMount() {
    const { streamUrl } = this.props;
    this.load(streamUrl);
    this.showTimer = setInterval(() => this.checkShow(), SHOW_CHECK_INTERVAL);
  }

  componentDidUpdate(prevProps) {
    const { streamUrl } = this.props;
    if (streamUrl !== prevProps.streamUrl) {
      videoPlayer.muted = true;
      this.resetStateAndLoadUrl(streamUrl);
    }
  }

  componentWillUnmount() {
    clearInterval(this.showTimer);
    clearInterval(this.infoTimer);
  }

  getCurrentSettings() {
    const { location } = this.props;
    const params = new URLSearchParams(location.search);
    const settings = params.get("settings")
      ? JSON.parse(params.get("settings"))
      : DEFAULT_CLIENT_SETTINGS;
    return settings;
  }

  setupStreamInfo(dashPlayer) {
    this.infoTimer = setInterval(() => {
      const activeStream = dashPlayer.getActiveStream();
      if (!activeStream) {
        return;
      }
      const streamInfo = activeStream.getStreamInfo();
      const dashMetrics = dashPlayer.getDashMetrics();
      const dashAdapter = dashPlayer.getDashAdapter();

      if (dashMetrics && streamInfo) {
        const periodIdx = streamInfo.index;
        const repSwitch = dashMetrics.getCurrentRepresentationSwitch(
          "audio",
          true
        );
        const audioBufferLevel = dashMetrics.getCurrentBufferLevel(
          "audio",
          true
        );
        const audioBitRate = repSwitch
          ? Math.round(
              dashAdapter.getBandwidthForRepresentation(
                repSwitch.to,
                periodIdx
              ) / 1000
            )
          : NaN;
        this.setState({
          audioBitRate,
          audioBufferLevel,
        });
      }
    }, POLLING_INTERVAL);
  }

  // The next show is written to the address of the last one. dash.js stops
  // asking for a manifest once it is static and does not report that change, so
  // the page looks itself: a static manifest ends the show, and another start
  // time is a new one.
  async checkShow() {
    const { streamUrl } = this.props;
    let mpd;
    try {
      const response = await fetch(streamUrl, { cache: "no-store" });
      mpd = new DOMParser().parseFromString(
        await response.text(),
        "application/xml"
      ).documentElement;
    } catch (err) {
      return; // no answer: the next check asks again
    }
    const { streamUrl: urlNow } = this.props;
    if (streamUrl !== urlNow || this.showStart === undefined) {
      return;
    }
    const type = mpd.getAttribute("type");
    const start = Date.parse(mpd.getAttribute("availabilityStartTime"));
    if (type === "static") {
      this.showStart = null;
      this.setState({ ended: true });
    } else if (type === "dynamic" && start !== this.showStart) {
      this.setState({ error: null });
      this.load(streamUrl);
    }
  }

  resetStateAndLoadUrl(streamUrl) {
    this.setState(DEFAULT_STATE, () => {
      this.load(streamUrl);
    });
  }

  load(url) {
    let { dashPlayer } = this.state;
    this.showStart = undefined; // until the manifest is loaded
    if (dashPlayer) {
      // if stream is being updated, just update the URL
      dashPlayer.attachSource(url);
      return;
    }

    dashPlayer = dashjs.MediaPlayer().create();
    const settings = this.getCurrentSettings();
    dashPlayer.updateSettings(settings);
    dashPlayer.initialize(videoPlayer, url, true);

    const readChannels = programmeChannelsReader();
    let channelsError = null;
    dashPlayer.on(dashjs.MediaPlayer.events.MANIFEST_LOADED, async (event) => {
      const { data } = event;
      if (this.showStart === undefined) {
        // null: the manifest of a show that has ended has no start time
        this.showStart = data.availabilityStartTime
          ? data.availabilityStartTime.getTime()
          : null;
      }
      // the newest Period: GPAC writes one per encoder run
      const period = data.Period_asArray[data.Period_asArray.length - 1];
      // GPAC gives the mimeType and no contentType
      const videoAdaptationSets = period.AdaptationSet_asArray.filter((elem) =>
        (elem.contentType || elem.mimeType || "").startsWith("video")
      );
      let numChannels;
      try {
        numChannels = await readChannels(
          period,
          new URL(data.url || url, window.location.href).href,
          data.availabilityStartTime
        );
      } catch (err) {
        // read again with the next manifest
        channelsError = err.message;
        this.setState({ isLoading: false, error: channelsError });
        return;
      }
      const readNow = channelsError;
      channelsError = null;
      this.setState(({ error }) => ({
        availabilityStartTime: data.availabilityStartTime,
        dashProfiles: data.profiles,
        ended: data.type === "static",
        // only the error of a channel count that is known now goes away
        error: readNow && error === readNow ? null : error,
        isLoading: false,
        liveLatency: dashPlayer.getCurrentLiveLatency(),
        minUpdatePeriod: data.minimumUpdatePeriod,
        numChannels,
        suggestedPresentationDelay: data.suggestedPresentationDelay,
        videoAdaptationSets,
      }));
    });
    dashPlayer.on(dashjs.MediaPlayer.events.ERROR, ({ error }) => {
      let errorMessage = error.message;
      if (
        error.code === dashjs.MediaPlayer.errors.DATA_UPDATE_FAILED_ERROR_CODE
      ) {
        // The manifest does not list enough segments yet, as in the first
        // seconds of a show. dash.js tries again with the next manifest.
        if (!videoPlayer.paused && videoPlayer.readyState > 2) {
          return;
        }
        errorMessage = WARMING_UP;
      }
      this.setState({
        isLoading: false,
        error: errorMessage,
      });
    });
    dashPlayer.on(dashjs.MediaPlayer.events.PLAYBACK_PLAYING, () => {
      this.setState(({ error }) => ({
        error: error === WARMING_UP ? null : error,
      }));
    });

    this.setupStreamInfo(dashPlayer);
    this.setState({
      dashPlayer,
    });
  }

  static renderHiddenVideoElementDiv() {
    return (
      <div style={{ display: "none" }}>
        <Video />
      </div>
    );
  }

  renderVideoBox() {
    const { isLoading, videoAdaptationSets } = this.state;
    // no sets yet: still loading, or an error came before the first manifest
    if (isLoading || !videoAdaptationSets) {
      return DashPlayer.renderHiddenVideoElementDiv();
    }
    if (!videoAdaptationSets.length) {
      return (
        <div className="VideoBox InfoBox">
          <div className="AudioOnlyBox">Audio-only Stream</div>
          {DashPlayer.renderHiddenVideoElementDiv()}
          {this.renderDashSettings()}
        </div>
      );
    }
    return (
      <div className="VideoBox InfoBox">
        <Video />
        <VideoInfo videoAdaptationSets={videoAdaptationSets} />
        {this.renderDashSettings()}
      </div>
    );
  }

  renderDashSettings() {
    const { dashPlayer } = this.state;
    return (
      <DashSettings
        clientSettings={this.getCurrentSettings()}
        onChange={(settings) => {
          dashPlayer.updateSettings(settings);
          history.push(`/webtools/?settings=${JSON.stringify(settings)}`);
        }}
      />
    );
  }

  render() {
    const { error, isLoading, numChannels } = this.state;
    const { streamName, streamUrl } = this.props;

    let body;
    // the sliders need the channel count, which can still be missing after an
    // error that is over
    if (isLoading || (!error && numChannels === null)) {
      body = (
        <div className="SearchingOrLoadingStreamsContainer">
          <div className="SearchingOrLoadingStreamsText">
            Loading {streamName}...
            <br />
            (it may take up to a minute for the stream to warm up...)
          </div>
        </div>
      );
    } else if (error) {
      body = <div className="ErrorBox">{error}</div>;
    } else {
      const {
        audioBitRate,
        audioBufferLevel,
        availabilityStartTime,
        dashProfiles,
        ended,
        liveLatency,
        minUpdatePeriod,
        suggestedPresentationDelay,
      } = this.state;

      body = (
        <>
          <div className="SliderBox InfoBox">
            <Typography variant="h6" gutterBottom>
              Audio Preview
            </Typography>
            <Divider />
            {/* the key: another channel count needs a new set of gain nodes */}
            <GainSliderBox
              key={numChannels}
              numChannels={numChannels}
              streamUrl={streamUrl}
            />
          </div>
          <div className="StreamInfoBox">
            <DashStreamInfo
              audioBitRate={audioBitRate}
              audioBufferLevel={audioBufferLevel}
              availabilityStartTime={availabilityStartTime}
              dashProfiles={dashProfiles}
              ended={ended}
              liveLatency={liveLatency}
              minUpdatePeriod={minUpdatePeriod}
              numChannels={numChannels}
              streamName={streamName}
              streamUrl={streamUrl}
              suggestedPresentationDelay={suggestedPresentationDelay}
            />
          </div>
        </>
      );
    }

    return (
      <div className="StreamInfoContainer">
        {this.renderVideoBox()}
        {body}
      </div>
    );
  }
}

DashPlayer.propTypes = {
  location: PropTypes.shape({
    search: PropTypes.string.isRequired,
  }).isRequired,
  streamName: PropTypes.string.isRequired,
  streamUrl: PropTypes.string.isRequired,
};

export default withRouter(DashPlayer);
