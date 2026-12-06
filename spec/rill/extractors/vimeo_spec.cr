require "../../spec_helper"

private def vimeo_extract(server : TestHTTPServer, url : String) : Rill::Media
  Rill::Extractors::Vimeo.new(server.url).extract(URI.parse(url), Rill::HTTPClient.new)
end

describe Rill::Extractors::Vimeo do
  it "matches Vimeo video, player, channel, group and album URLs" do
    extractor = Rill::Extractors::Vimeo.new

    [
      "https://vimeo.com/56015672",
      "http://www.vimeo.com/56015672?foo=bar",
      "https://vimeo.com/56015672/",
      "https://vimeo.com/channels/staffpicks/56015672",
      "https://vimeo.com/groups/travelhd/videos/56015672",
      "https://vimeo.com/album/2632481/video/79010983",
      "https://vimeo.com/showcase/2632481/video/79010983",
      "https://vimeo.com/video/56015672",
      "https://vimeo.com/56015672/a1b2c3d4e5",
      "https://player.vimeo.com/video/56015672",
      "https://player.vimeo.com/video/56015672?h=a1b2c3d4e5",
      "https://vimeo.com/user/review/56015672/a1b2c3d4e5",
      "https://vimeo.com/ondemand/example/123456",
    ].each do |url|
      extractor.matches?(URI.parse(url)).should be_true
    end

    [
      "https://vimeo.com/",
      "https://vimeo.com/channels/staffpicks",
      "https://vimeo.com/groups/travelhd",
      "https://vimeo.com/album/2632481",
      "https://vimeo.com/someuser",
      "https://player.vimeo.com/",
      "https://player.vimeo.com/video/abc",
      "https://vimeo.com.evil.com/56015672",
      "https://notvimeo.com/56015672",
      "https://example.com/video/56015672",
      "ftp://vimeo.com/56015672",
    ].each do |url|
      extractor.matches?(URI.parse(url)).should be_false
    end
  end

  it "is registered for Vimeo URLs" do
    registry = Rill::ExtractorRegistry.default

    registry.extractor_for("https://vimeo.com/56015672").should eq(Rill::Extractors::Vimeo)
    registry.extractor_for("https://player.vimeo.com/video/56015672").should eq(Rill::Extractors::Vimeo)
  end

  it "extracts progressive, HLS and DASH formats from the player config" do
    server = TestHTTPServer.new
    server.on("/video/56015672/config") do |_, response|
      response.content_type = "application/json"
      response.print(fixture("vimeo", "config.json"))
    end
    server.start

    begin
      media = vimeo_extract(server, "https://vimeo.com/channels/staffpicks/56015672")
      media.validate!

      media.id.should eq("56015672")
      media.title.should eq("youtube-dl test video - ♥★ \"'幾行最強 ä")
      media.uploader.should eq("Filippo Valsorda")
      media.duration_seconds.should eq(10.0)
      media.extractor.should eq("vimeo")
      media.thumbnail_url.to_s.should eq("https://i.vimeocdn.com/video/440665496-1280.jpg")
      media.is_live?.should be_false
      media.formats.map(&.format_id).should eq([
        "http-360p",
        "http-720p",
        "http-720p-2",
        "hls-akfire_interconnect_quic",
        "hls-fastly_skyfire",
        "dash-akfire_interconnect_quic",
      ])

      low = media.formats.first
      low.protocol.should eq(Rill::FormatProtocol::Http)
      low.url.to_s.should eq("https://vod.example.com/360.mp4")
      low.width.should eq(640)
      low.height.should eq(360)
      low.fps.should eq(25.0)
      low.bitrate.should eq(800_000_i64)
      low.container.should eq("mp4")

      hls = media.formats[3]
      hls.protocol.should eq(Rill::FormatProtocol::Hls)
      hls.url.to_s.should eq("https://vod.example.com/hls/playlist.m3u8")

      dash = media.formats.last
      dash.protocol.should eq(Rill::FormatProtocol::Dash)
      dash.url.to_s.should eq("https://vod.example.com/dash/master.mpd?query_string_ranges=1")

      server.requests.map(&.path).should eq(["/video/56015672/config"])
    ensure
      server.close
    end
  end

  it "sends the unlisted hash and referer to the player config" do
    server = TestHTTPServer.new
    server.on("/video/56015672/config") do |_, response|
      response.print(fixture("vimeo", "config.json"))
    end
    server.start

    begin
      vimeo_extract(server, "https://player.vimeo.com/video/56015672?h=a1b2c3d4e5")
      vimeo_extract(server, "https://vimeo.com/56015672/a1b2c3d4e5")

      server.requests.map(&.query).should eq(["h=a1b2c3d4e5", "h=a1b2c3d4e5"])
    ensure
      server.close
    end
  end

  it "reports password protected videos as unavailable" do
    server = TestHTTPServer.new
    server.on("/video/175391/config") do |_, response|
      response.print(fixture("vimeo", "config_password.json"))
    end
    server.on("/video/175392/config") do |_, response|
      response.status = :forbidden
      response.print(%({"message":"This video is protected by a password."}))
    end
    server.start

    begin
      expect_raises(Rill::MediaUnavailableError, /password protected/) do
        vimeo_extract(server, "https://vimeo.com/175391")
      end

      expect_raises(Rill::MediaUnavailableError, /password protected/) do
        vimeo_extract(server, "https://vimeo.com/175392")
      end
    ensure
      server.close
    end
  end

  it "reports removed and private videos as unavailable" do
    server = TestHTTPServer.new
    server.on("/video/404/config") do |_, response|
      response.status = :not_found
    end
    server.on("/video/403/config") do |_, response|
      response.status = :forbidden
    end
    server.start

    begin
      expect_raises(Rill::MediaUnavailableError, /removed or does not exist/) do
        vimeo_extract(server, "https://vimeo.com/404")
      end

      expect_raises(Rill::MediaUnavailableError, /private or restricted/) do
        vimeo_extract(server, "https://vimeo.com/403")
      end
    ensure
      server.close
    end
  end

  it "reports configs without playable files as unavailable" do
    server = TestHTTPServer.new
    server.on("/video/99/config") do |_, response|
      response.print(fixture("vimeo", "config_empty.json"))
    end
    server.on("/video/98/config") do |_, response|
      response.print("<html>nope</html>")
    end
    server.start

    begin
      expect_raises(Rill::MediaUnavailableError, /no playable files/) do
        vimeo_extract(server, "https://vimeo.com/99")
      end

      expect_raises(Rill::MediaUnavailableError, /not valid JSON/) do
        vimeo_extract(server, "https://vimeo.com/98")
      end
    ensure
      server.close
    end
  end

  it "rejects review and on-demand links without requesting anything" do
    server = TestHTTPServer.new
    server.start

    begin
      expect_raises(Rill::MediaUnavailableError, /not supported/) do
        vimeo_extract(server, "https://vimeo.com/user/review/56015672/a1b2c3d4e5")
      end

      expect_raises(Rill::MediaUnavailableError, /not supported/) do
        vimeo_extract(server, "https://vimeo.com/ondemand/example/123456")
      end

      server.requests.should be_empty
    ensure
      server.close
    end
  end
end
