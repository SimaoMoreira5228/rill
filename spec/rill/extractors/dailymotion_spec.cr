require "../../spec_helper"

private def dailymotion_server(media : String, metadata : String, xid : String = "x5kesuj") : TestHTTPServer
  server = TestHTTPServer.new

  server.on("/oauth/token") do |_, response|
    response.headers["Content-Type"] = "application/json"
    response.print(fixture("dailymotion", "token.json"))
  end
  server.on("/") do |_, response|
    response.headers["Content-Type"] = "application/json"
    response.print(fixture("dailymotion", media))
  end
  server.on("/player/metadata/video/#{xid}") do |_, response|
    response.headers["Content-Type"] = "application/json"
    response.print(fixture("dailymotion", metadata).gsub("__BASE__", server.url))
  end
  server.on("/cdn/master.m3u8") do |_, response|
    response.print(fixture("dailymotion", "master.m3u8"))
  end
  {"/cdn/360/index.m3u8", "/cdn/720/index.m3u8"}.each do |path|
    server.on(path) do |_, response|
      response.print(fixture("dailymotion", "media.m3u8"))
    end
  end

  server.start
  server
end

describe Rill::Extractors::Dailymotion do
  it "matches Dailymotion video, embed, and player URLs" do
    extractor = Rill::Extractors::Dailymotion.new

    [
      "http://www.dailymotion.com/video/x5kesuj_office-christmas-party-review_news",
      "https://www.dailymotion.com/video/x3z49k?playlist=xv4bw",
      "https://dailymotion.com/video/xhza0o",
      "https://www.dailymotion.com/embed/video/x8u4owg",
      "https://www.dailymotion.com/crawler/video/x8u4owg",
      "http://www.dailymotion.com/swf/video/x3n92nf",
      "http://www.dailymotion.com/swf/x3ss1m_funny-magic-trick_fun",
      "https://geo.dailymotion.com/player.html?video=x89eyek&mute=true",
      "https://geo.dailymotion.com/player/xmyye.html?video=x93blhi",
      "https://geo.dailymotion.com/player/x86gw.html?video=k46oCapRs4iikoz9DWy",
      "https://www.dailymotion.fr/video/x5kesuj",
      "https://www.lequipe.fr/video/x791mem",
      "https://dai.ly/x94cnnk",
    ].each do |value|
      extractor.matches?(URI.parse(value)).should be_true
    end

    [
      "https://www.dailymotion.com/playlist/x7wdsj",
      "https://www.dailymotion.com/user/nqtv",
      "https://www.dailymotion.com/video/",
      "https://geo.dailymotion.com/player/xf7zn.html?playlist=x7wdsj",
      "https://dailymotion.com.evil.com/video/x5kesuj",
      "https://notdailymotion.com/video/x5kesuj",
      "https://example.com/video/x5kesuj",
      "https://dai.ly/",
      "ftp://www.dailymotion.com/video/x5kesuj",
    ].each do |value|
      extractor.matches?(URI.parse(value)).should be_false
    end
  end

  it "extracts HTTP and HLS formats with metadata" do
    server = dailymotion_server("media.json", "metadata.json")

    begin
      extractor = Rill::Extractors::Dailymotion.new(server.url, server.url)
      media = extractor.extract(
        URI.parse("https://www.dailymotion.com/video/x5kesuj_office-christmas-party-review_news"),
        Rill::HTTPClient.new,
      )
      media.validate!

      media.id.should eq("x5kesuj")
      media.title.should eq("Office Christmas Party Review")
      media.description.should eq("A short test clip.")
      media.uploader.should eq("Deadline")
      media.duration_seconds.should eq(187.0)
      media.upload_date.should eq("2017-05-01")
      media.is_live?.should be_false
      media.thumbnail_url.not_nil!.to_s.should eq("https://s1.dmcdn.net/v/large.jpg")

      media.formats.size.should eq(4)

      hls = media.formats.select { |format| format.protocol.hls? }
      hls.map(&.height).should eq([360, 720])
      hls.first.url.to_s.should eq("#{server.url}/cdn/360/index.m3u8")

      sd = media.formats.find { |format| format.format_id == "http-380" }.not_nil!
      sd.protocol.http?.should be_true
      sd.width.should eq(640)
      sd.height.should eq(360)
      sd.url.to_s.should eq("#{server.url}/cdn/H264-640x360/video.mp4")

      hd = media.formats.find { |format| format.format_id == "http-720@60" }.not_nil!
      hd.height.should eq(720)
      hd.fps.should eq(60.0)

      server.requests.map(&.path).should contain("/player/metadata/video/x5kesuj")
    ensure
      server.close
    end
  end

  it "reports geo-restricted videos with the allowed countries" do
    server = dailymotion_server("media_geo.json", "metadata_geo.json", "xhza0o")

    begin
      extractor = Rill::Extractors::Dailymotion.new(server.url, server.url)

      error = expect_raises(Rill::MediaUnavailableError) do
        extractor.extract(URI.parse("http://www.dailymotion.com/video/xhza0o"), Rill::HTTPClient.new)
      end

      error.message.to_s.should contain("geo-restricted")
      error.message.to_s.should contain("FR, BE")
    ensure
      server.close
    end
  end

  it "reports private videos from the player error" do
    server = dailymotion_server("media.json", "metadata_private.json")

    begin
      extractor = Rill::Extractors::Dailymotion.new(server.url, server.url)

      error = expect_raises(Rill::MediaUnavailableError) do
        extractor.extract(URI.parse("https://dai.ly/x5kesuj"), Rill::HTTPClient.new)
      end

      error.message.to_s.should contain("This video is private")
    ensure
      server.close
    end
  end

  it "reports removed videos from the API errors" do
    server = dailymotion_server("media_missing.json", "metadata.json")

    begin
      extractor = Rill::Extractors::Dailymotion.new(server.url, server.url)

      error = expect_raises(Rill::MediaUnavailableError) do
        extractor.extract(URI.parse("https://www.dailymotion.com/video/x5kesuj"), Rill::HTTPClient.new)
      end

      error.message.to_s.should contain("Video not found")
    ensure
      server.close
    end
  end

  it "reports a missing player metadata document" do
    server = TestHTTPServer.new
    server.on("/oauth/token") do |_, response|
      response.print(fixture("dailymotion", "token.json"))
    end
    server.on("/") do |_, response|
      response.print(fixture("dailymotion", "media.json"))
    end
    server.start

    begin
      extractor = Rill::Extractors::Dailymotion.new(server.url, server.url)

      expect_raises(Rill::MediaUnavailableError, "video is unavailable (404)") do
        extractor.extract(URI.parse("https://www.dailymotion.com/video/x5kesuj"), Rill::HTTPClient.new)
      end
    ensure
      server.close
    end
  end
end
