require "../../spec_helper"

private VIDEO_ID   = "6718335390845095173"
private VIDEO_PATH = "/@scout2015/video/#{VIDEO_ID}"

private def serve_page(server : TestHTTPServer, path : String, name : String, cookie : Bool = false) : Nil
  server.on(path) do |_, response|
    response.content_type = "text/html"
    response.headers["Set-Cookie"] = "ttwid=abc123; Path=/; Domain=127.0.0.1" if cookie
    response.print(fixture("tiktok", name))
  end
end

private def extract_failure(name : String) : Rill::MediaUnavailableError
  server = TestHTTPServer.new
  serve_page(server, VIDEO_PATH, name)
  server.start

  begin
    extractor = Rill::Extractors::TikTok.new(server.url)
    client = Rill::HTTPClient.new

    begin
      extractor.extract(URI.parse("https://www.tiktok.com#{VIDEO_PATH}"), client)
    rescue ex : Rill::MediaUnavailableError
      return ex
    end

    raise "expected MediaUnavailableError"
  ensure
    server.close
  end
end

describe Rill::Extractors::TikTok do
  it "matches video, photo and short link URLs" do
    extractor = Rill::Extractors::TikTok.new

    extractor.matches?(URI.parse("https://www.tiktok.com#{VIDEO_PATH}")).should be_true
    extractor.matches?(URI.parse("https://tiktok.com#{VIDEO_PATH}?lang=en")).should be_true
    extractor.matches?(URI.parse("https://m.tiktok.com#{VIDEO_PATH}/")).should be_true
    extractor.matches?(URI.parse("https://www.tiktok.com/@/video/#{VIDEO_ID}")).should be_true
    extractor.matches?(URI.parse("https://www.tiktok.com/@scout2015/photo/#{VIDEO_ID}")).should be_true
    extractor.matches?(URI.parse("https://vm.tiktok.com/ZTR45GpSF/")).should be_true
    extractor.matches?(URI.parse("https://vt.tiktok.com/ZSe4FqkKd")).should be_true
    extractor.matches?(URI.parse("https://www.tiktok.com/t/ZTRC5xgJp")).should be_true

    extractor.matches?(URI.parse("https://www.tiktok.com/@scout2015")).should be_false
    extractor.matches?(URI.parse("https://www.tiktok.com/@scout2015/video/abc")).should be_false
    extractor.matches?(URI.parse("https://www.tiktok.com/tag/cats")).should be_false
    extractor.matches?(URI.parse("https://www.tiktok.com.evil.com#{VIDEO_PATH}")).should be_false
    extractor.matches?(URI.parse("https://example.com#{VIDEO_PATH}")).should be_false
    extractor.matches?(URI.parse("ftp://www.tiktok.com#{VIDEO_PATH}")).should be_false
  end

  it "is selected by the default registry" do
    registry = Rill::ExtractorRegistry.default

    registry.extractor_for("https://www.tiktok.com#{VIDEO_PATH}").should eq(Rill::Extractors::TikTok)
    registry.extractor_for("https://vm.tiktok.com/ZTR45GpSF/").should eq(Rill::Extractors::TikTok)
  end

  it "extracts formats and metadata from the rehydration data" do
    server = TestHTTPServer.new
    serve_page(server, VIDEO_PATH, "video.html", cookie: true)
    server.start

    begin
      extractor = Rill::Extractors::TikTok.new(server.url)
      url = URI.parse("https://www.tiktok.com#{VIDEO_PATH}")
      media = extractor.extract(url, Rill::HTTPClient.new).as(Rill::Media)

      media.id.should eq(VIDEO_ID)
      media.extractor.should eq("tiktok")
      media.uploader.should eq("scout2015")
      media.title.should start_with("Scramble up ur name")
      media.description.to_s.should contain("#foryoupage")
      media.duration_seconds.should eq(10.0)
      media.upload_date.should eq("2019-07-27")
      media.thumbnail_url.to_s.should eq("https://p16-common-sign.example.com/cover.image")
      media.validate!

      ids = media.formats.map(&.format_id)
      ids.should eq([
        "h264_540p_2240963",
        "h264_540p_992286",
        "h265_720p_1175403",
        "play",
        "download",
        "audio",
      ])

      best = media.formats.first
      best.container.should eq("mp4")
      best.video_codec.should eq("h264")
      best.audio_codec.should eq("aac")
      best.width.should eq(576)
      best.height.should eq(1024)
      best.bitrate.should eq(2_240_963_i64)
      best.filesize.should eq(2_953_029_i64)
      best.headers["Referer"].should eq("#{server.url}#{VIDEO_PATH}")
      best.headers["Cookie"].should eq("ttwid=abc123")

      media.formats[2].video_codec.should eq("h265")
      media.formats[4].note.should eq("watermarked")

      audio = media.formats.last
      audio.kind.should eq(Rill::FormatKind::Audio)
      audio.container.should eq("mp3")
    ensure
      server.close
    end
  end

  it "resolves short links through the redirect" do
    server = TestHTTPServer.new
    server.on("/t/ZTRC5xgJp") do |_, response|
      response.status_code = 302
      response.headers["Location"] = "#{server.url}#{VIDEO_PATH}?_r=1"
    end
    serve_page(server, VIDEO_PATH, "video.html")
    server.start

    begin
      extractor = Rill::Extractors::TikTok.new(server.url)
      media = extractor.extract(URI.parse("#{server.url}/t/ZTRC5xgJp"), Rill::HTTPClient.new).as(Rill::Media)

      media.id.should eq(VIDEO_ID)
      media.webpage_url.to_s.should eq("#{server.url}#{VIDEO_PATH}")
    ensure
      server.close
    end
  end

  it "rejects short links that lead away from videos" do
    server = TestHTTPServer.new
    server.on("/t/dead") do |_, response|
      response.status_code = 302
      response.headers["Location"] = "#{server.url}/?_r=1"
    end
    server.on("/") do |_, response|
      response.print("home")
    end
    server.on("/@scout2015/photo/#{VIDEO_ID}") do |_, response|
      response.print("photo")
    end
    server.on("/t/photo") do |_, response|
      response.status_code = 302
      response.headers["Location"] = "#{server.url}/@scout2015/photo/#{VIDEO_ID}"
    end
    server.start

    begin
      extractor = Rill::Extractors::TikTok.new(server.url)

      dead = expect_raises(Rill::MediaUnavailableError) do
        extractor.extract(URI.parse("#{server.url}/t/dead"), Rill::HTTPClient.new)
      end
      dead.message.to_s.should contain("does not lead to a video")

      photo = expect_raises(Rill::MediaUnavailableError) do
        extractor.extract(URI.parse("#{server.url}/t/photo"), Rill::HTTPClient.new)
      end
      photo.message.to_s.should contain("photo posts are not supported")
    ensure
      server.close
    end
  end

  it "rejects photo posts clearly" do
    extractor = Rill::Extractors::TikTok.new

    url = URI.parse("https://www.tiktok.com/@scout2015/photo/#{VIDEO_ID}")

    error = expect_raises(Rill::MediaUnavailableError) do
      extractor.extract(url, Rill::HTTPClient.new)
    end

    error.message.to_s.should contain("photo posts are not supported")
  end

  it "reports private posts" do
    extract_failure("private.html").message.to_s.should contain("private")
  end

  it "reports removed posts with the status code" do
    message = extract_failure("removed.html").message.to_s

    message.should contain("status 10201")
    message.should contain("item_not_exist")
  end

  it "reports region blocked posts" do
    extract_failure("region.html").message.to_s.should contain("region")
  end

  it "reports challenge pages without rehydration data" do
    extract_failure("challenge.html").message.to_s.should contain("no rehydration data")
  end

  it "reports missing pages" do
    server = TestHTTPServer.new
    server.start

    begin
      extractor = Rill::Extractors::TikTok.new(server.url)

      error = expect_raises(Rill::MediaUnavailableError) do
        extractor.extract(URI.parse("https://www.tiktok.com#{VIDEO_PATH}"), Rill::HTTPClient.new)
      end

      error.message.to_s.should contain("404")
    ensure
      server.close
    end
  end
end
