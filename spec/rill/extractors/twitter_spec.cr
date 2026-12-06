require "../../spec_helper"

private def with_twitter_server(&)
  server = TestHTTPServer.new
  yield server
ensure
  server.try(&.close)
end

private def serve_status(server : TestHTTPServer, body : String) : Nil
  server.on("/tweet-result") do |_, response|
    response.print(body)
  end
  server.start
end

private def extract_twitter(server : TestHTTPServer, url : String) : Rill::Media
  Rill::Extractors::Twitter.new(server.url).extract(URI.parse(url), Rill::HTTPClient.new)
end

describe Rill::Extractors::Twitter do
  it "matches twitter.com and x.com status URLs" do
    extractor = Rill::Extractors::Twitter.new

    extractor.matches?(URI.parse("https://twitter.com/padcam/status/1668037571351183361")).should be_true
    extractor.matches?(URI.parse("https://www.twitter.com/padcam/status/1668037571351183361?s=20")).should be_true
    extractor.matches?(URI.parse("https://mobile.twitter.com/padcam/status/1668037571351183361")).should be_true
    extractor.matches?(URI.parse("https://x.com/padcam/status/1668037571351183361")).should be_true
    extractor.matches?(URI.parse("https://mobile.x.com/padcam/status/1668037571351183361/video/1")).should be_true
    extractor.matches?(URI.parse("https://x.com/i/web/status/1668037571351183361")).should be_true
    extractor.matches?(URI.parse("https://twitter.com/statuses/1668037571351183361")).should be_true

    extractor.matches?(URI.parse("https://fxtwitter.com/padcam/status/1668037571351183361")).should be_false
    extractor.matches?(URI.parse("https://vxtwitter.com/padcam/status/1668037571351183361")).should be_false
    extractor.matches?(URI.parse("https://twitter.com.evil.com/padcam/status/1668037571351183361")).should be_false
    extractor.matches?(URI.parse("https://nottwitter.com/padcam/status/1668037571351183361")).should be_false
    extractor.matches?(URI.parse("https://x.com/padcam")).should be_false
    extractor.matches?(URI.parse("https://x.com/padcam/status/abc")).should be_false
    extractor.matches?(URI.parse("ftp://x.com/padcam/status/1668037571351183361")).should be_false
  end

  it "is registered for status URLs" do
    registry = Rill::ExtractorRegistry.default

    registry.extractor_for("https://x.com/padcam/status/1668037571351183361").should eq(Rill::Extractors::Twitter)
  end

  it "extracts mp4 variants, HLS formats, and metadata" do
    with_twitter_server do |server|
      hls_url = "#{server.url}/video/master.m3u8"
      server.on("/video/master.m3u8") { |_, response| response.print(fixture("twitter", "master.m3u8")) }
      {"/video/270.m3u8", "/video/720.m3u8"}.each do |path|
        server.on(path) { |_, response| response.print(fixture("twitter", "media.m3u8")) }
      end
      serve_status(server, fixture("twitter", "video.json").sub("HLS_URL", hls_url))

      media = extract_twitter(server, "https://x.com/padcam/status/1668037571351183361")
      media.validate!

      media.id.should eq("1668037571351183361")
      media.title.should eq("Pad Cam - Launch day footage from the pad")
      media.description.should eq("Launch day footage from the pad https://t.co/AbC123xyz")
      media.uploader.should eq("Pad Cam")
      media.upload_date.should eq("20230612")
      media.duration_seconds.not_nil!.should be_close(12.48, 0.001)
      media.thumbnail_url.not_nil!.to_s.should eq(
        "https://pbs.twimg.com/ext_tw_video_thumb/1668/pu/img/thumb.jpg",
      )

      media.formats.map(&.format_id).should eq(["hls-1", "hls-2", "http-256", "http-2176"])

      high = media.formats.find { |format| format.format_id == "http-2176" }.not_nil!
      high.protocol.should eq(Rill::FormatProtocol::Http)
      high.container.should eq("mp4")
      high.width.should eq(1280)
      high.height.should eq(720)
      high.bitrate.should eq(2_176_000)

      hls = media.formats.first
      hls.protocol.should eq(Rill::FormatProtocol::Hls)
      hls.height.should eq(270)

      request = server.requests.find { |item| item.path == "/tweet-result" }.not_nil!
      request.query_params["id"].should eq("1668037571351183361")
      request.query_params["token"].should_not be_empty
    end
  end

  it "extracts GIFs served as a single mp4" do
    with_twitter_server do |server|
      serve_status(server, fixture("twitter", "gif.json"))

      media = extract_twitter(server, "https://twitter.com/gifmaker/status/1700000000000000001")
      media.validate!

      media.title.should eq("Gif Maker - A looping GIF")
      media.formats.size.should eq(1)
      media.formats.first.format_id.should eq("http-0")
      media.formats.first.bitrate.should be_nil
      media.formats.first.url.to_s.should eq("https://video.twimg.com/tweet_video/abc.mp4")
    end
  end

  it "fails for protected or removed posts" do
    with_twitter_server do |server|
      serve_status(server, fixture("twitter", "protected.json"))

      error = expect_raises(Rill::MediaUnavailableError) do
        extract_twitter(server, "https://x.com/padcam/status/1668037571351183361")
      end
      error.message.to_s.should contain("You're unable to view this post")
    end
  end

  it "fails for deleted posts" do
    with_twitter_server do |server|
      serve_status(server, fixture("twitter", "deleted.html"))

      error = expect_raises(Rill::MediaUnavailableError) do
        extract_twitter(server, "https://x.com/padcam/status/1668037571351183361")
      end
      error.message.to_s.should contain("not found or has been deleted")
    end
  end

  it "fails for posts without video" do
    with_twitter_server do |server|
      serve_status(server, fixture("twitter", "photo.json"))

      error = expect_raises(Rill::MediaUnavailableError) do
        extract_twitter(server, "https://x.com/photog/status/1668037571351183361")
      end
      error.message.to_s.should contain("no video")
    end
  end

  it "fails when the requested video number does not exist" do
    with_twitter_server do |server|
      serve_status(server, fixture("twitter", "gif.json"))

      expect_raises(Rill::MediaUnavailableError) do
        extract_twitter(server, "https://x.com/gifmaker/status/1700000000000000001/video/2")
      end
    end
  end
end
