require "test_helper"
require "mocha/minitest"

class PhotoGiftRecognitionJobTest < ActiveJob::TestCase
  Result = YandexAi::PhotoReader::Result

  setup do
    @env = ENV.to_h.slice("TELEGRAM_BOT_TOKEN", "PHOTO_GIFTS_ENABLED")
    ENV["TELEGRAM_BOT_TOKEN"] = "token"
    ENV["PHOTO_GIFTS_ENABLED"] = "true"
    GiftSuggestion.stubs(:enabled?).returns(true)
    @owner = User.create!(telegram_id: 97_301, first_name: "Owner", photo_ai_consented_at: Time.current)
    @list = @owner.wishlists.create!(title: "Birthday")
    @sent = []
    @api = stub("api")
    @api.stubs(:send_message).with { |params| @sent << params; true }
    @edited = []
    @api.stubs(:edit_message_text).with { |params| @edited << params; true }
    @api.stubs(:edit_message_caption).with { |params| @edited << params.merge(text: params[:caption]); true }
    @api.stubs(:send_photo).with { |params| @sent << params.merge(text: params[:caption]); true }
      .returns(Telegram::Bot::Types::Message.new(message_id: 777, date: 1, chat: { id: 1, type: "private" }))
    Telegram::Bot::Client.stubs(:new).returns(stub(api: @api))
    @files = stub("files")
    @files.stubs(:download).returns("\xFF\xD8\xFFjpeg".b)
    Bot::TelegramFile.stubs(:new).returns(@files)
    @reader = stub("reader")
    YandexAi::PhotoReader.stubs(:new).returns(@reader)
  end

  teardown { @env.each { |key, value| ENV[key] = value } }

  def recognize(id, version)
    perform_enqueued_jobs(only: [ PhotoGiftReviewJob, PhotoGiftAutoSaveJob ]) { PhotoGiftRecognitionJob.perform_now(id, version) }
  end

  def start(caption: nil)
    draft = nil
    assert_enqueued_jobs(1, only: PhotoGiftRecognitionJob) do
      draft = PhotoGiftDraft.start!(@owner, chat_id: @owner.telegram_id, message_id: 10 + PhotoGiftDraft.count,
        file_id: "photo-large", file_unique_id: "u", photo_file_id: "photo-large", media_kind: "photo",
        media_status: "ready", caption: caption)
    end
    assert_equal "pending", draft.status
    draft
  end

  test "fills the draft, counts the call and sends the review" do
    draft = start
    @reader.expects(:call).with("\xFF\xD8\xFFjpeg".b, caption: nil)
      .returns(Result.new(title: "Ботинки BOSS", price: BigDecimal("20990"), description: "Детали: размер 43"))

    assert_difference("AiCall.count") { recognize(draft.id, draft.version) }

    draft.reload
    assert_equal "ready", draft.status
    assert_equal({ "title" => "Ботинки BOSS", "price" => "20990.0", "description" => "Детали: размер 43" }, draft.fields)
    assert_equal 1, @sent.size
    assert_equal @owner.telegram_id, @sent.last[:chat_id]
    assert_includes @sent.last[:text], "Ботинки BOSS"
    assert_includes @sent.last[:text], "≈ 20"
    assert_equal 0, Item.count, "nothing is published before the person saves"
  end

  test "the person's caption wins over the model" do
    draft = start(caption: "Ботинки на зиму")
    @reader.expects(:call).with(anything, caption: "Ботинки на зиму")
      .returns(Result.new(title: "Ботинки BOSS", price: BigDecimal("20990"), description: nil))

    recognize(draft.id, draft.version)

    assert_equal "Ботинки на зиму", draft.reload.fields["title"]
    assert_equal "20990.0", draft.fields["price"]
  end

  test "a repeated job calls the model once" do
    draft = start
    version = draft.version
    @reader.expects(:call).once.returns(Result.new(title: "Лампа", price: nil, description: nil))

    recognize(draft.id, version)
    recognize(draft.id, version)

    assert_equal 1, @sent.size
  end

  test "a draft the person moved on from is left alone" do
    draft = start
    version = draft.version
    draft.manual!(expected_version: version)
    @reader.expects(:call).never
    @files.expects(:download).never

    assert_no_difference("AiCall.count") { recognize(draft.id, version) }
    assert_equal "ready", draft.reload.status
    assert_empty @sent
  end

  test "an edit during recognition beats the late result" do
    draft = start
    version = draft.version
    @reader.expects(:call).with do
      draft.update_field!("title", "Мой вариант", expected_version: draft.reload.version)
      true
    end.returns(Result.new(title: "Лампа", price: BigDecimal("100"), description: nil))

    recognize(draft.id, version)

    assert_equal({ "title" => "Мой вариант" }, draft.reload.fields)
    assert_empty @sent, "the person is already looking at their own edit"
  end

  test "the daily cap fails the draft into the manual review without downloading" do
    draft = start
    AiCall.stubs(:reserve!).returns(:user_limit)
    @files.expects(:download).never

    recognize(draft.id, draft.version)

    assert_equal [ "failed", "user_limit" ], [ draft.reload.status, draft.error_code ]
    assert_includes @sent.last[:text], I18n.t("bot.photo_gift.failed_limit")
  end

  test "model errors, empty pictures and broken downloads fail with a retry" do
    { YandexAi::Client::Error.new("timeout") => "timeout", nil => "no_product",
      Bot::TelegramFile::Error.new("too_large") => "file_too_large" }.each do |problem, code|
      draft = start
      if problem.is_a?(Bot::TelegramFile::Error)
        @files.stubs(:download).raises(problem)
      elsif problem
        @reader.stubs(:call).raises(problem)
      else
        @reader.stubs(:call).returns(nil)
      end

      recognize(draft.id, draft.version)

      assert_equal [ "failed", code ], [ draft.reload.status, draft.error_code ]
      assert_includes @sent.last[:text], I18n.t("bot.photo_gift.failed")
      buttons = @sent.last[:reply_markup].inline_keyboard.flatten.map(&:callback_data)
      assert_includes buttons, "pg:r:#{draft.id}:#{draft.version}"
      @files.unstub(:download)
      @files.stubs(:download).returns("\xFF\xD8\xFFjpeg".b)
    end
  end

  test "a retry is read again" do
    draft = start
    @reader.stubs(:call).raises(YandexAi::Client::Error.new("timeout"))
    recognize(draft.id, draft.version)

    assert_enqueued_with(job: PhotoGiftRecognitionJob) { draft.reload.retry_recognition!(expected_version: draft.version) }
    @reader.stubs(:call).returns(Result.new(title: "Лампа", price: nil, description: nil))
    recognize(draft.id, draft.reload.version)
    assert_equal [ "ready", "Лампа" ], [ draft.reload.status, draft.fields["title"] ]
  end

  test "an undelivered review is retried and the result kept" do
    draft = start
    @reader.expects(:call).once.returns(Result.new(title: "Лампа", price: nil, description: nil))
    @api.expects(:send_photo).times(3).raises(Faraday::TimeoutError)

    recognize(draft.id, draft.version)
    assert_equal "ready", draft.reload.status
  end

  test "a draft closed before delivery gets no late review" do
    draft = start
    version = draft.version
    @reader.stubs(:call).returns(Result.new(title: "Лампа", price: nil, description: nil))
    PhotoGiftRecognitionJob.perform_now(draft.id, version)
    draft.reload.cancel!(expected_version: draft.version)

    perform_enqueued_jobs(only: PhotoGiftReviewJob)
    assert_empty @sent
  end

  test "a stalled draft stays manual after other changes" do
    draft = start
    travel 3.minutes do
      draft.reload.remove_photo!(expected_version: draft.version)
      assert draft.reload.recognition_stalled?
      context = Object.new.extend(Bot::Helpers)
      assert_includes Bot::Presenters::PhotoGiftPresenter.new(draft, @owner, context).text, I18n.t("bot.photo_gift.card_hint", list: "").split(". ").last
    end
  end

  test "switching the feature off stops queued work" do
    draft = start
    ENV["PHOTO_GIFTS_ENABLED"] = "false"
    @reader.expects(:call).never
    recognize(draft.id, draft.version)
    assert_equal "pending", draft.reload.status
  end

  test "switching the feature off stops a review queued after recognition" do
    draft = start
    @reader.stubs(:call).returns(Result.new(title: "Лампа", price: nil, description: nil))
    PhotoGiftRecognitionJob.perform_now(draft.id, draft.version)
    draft.reload
    assert_equal "ready", draft.status
    before = draft.attributes

    ENV["PHOTO_GIFTS_ENABLED"] = "false"
    Telegram::Bot::Client.expects(:new).never
    perform_enqueued_jobs(only: PhotoGiftReviewJob)

    assert_equal before, draft.reload.attributes
    assert_empty @sent
    assert_empty @edited
  end

  test "switching the feature off stops a queued saved gift confirmation" do
    draft = start(caption: "Лампа")
    draft.manual!(expected_version: draft.version)
    status, item = draft.save_gift!(expected_version: draft.version)
    assert_equal :saved, status
    PhotoGiftReviewJob.perform_later(draft.id, draft.version)

    ENV["PHOTO_GIFTS_ENABLED"] = "false"
    Telegram::Bot::Client.expects(:new).never
    perform_enqueued_jobs(only: PhotoGiftReviewJob)

    assert_equal item.id, draft.reload.item_id
    assert item.reload.persisted?
    assert_empty @sent
    assert_empty @edited
  end

  test "switching the feature off stops an already scheduled review retry" do
    draft = start(caption: "Лампа")
    draft.manual!(expected_version: draft.version)
    @api.expects(:send_photo).once.raises(Faraday::TimeoutError)
    assert_enqueued_jobs(1, only: PhotoGiftReviewJob) do
      PhotoGiftReviewJob.perform_now(draft.id, draft.version)
    end
    @sent.clear # Ignore the failed attempt recorded by the API stub's matcher.

    ENV["PHOTO_GIFTS_ENABLED"] = "false"
    Telegram::Bot::Client.expects(:new).never
    perform_enqueued_jobs(only: PhotoGiftReviewJob)

    assert_equal "ready", draft.reload.status
    assert_empty @sent
    assert_empty @edited
  end

  test "a stalled draft offers the manual review" do
    draft = start
    context = Object.new.extend(Bot::Helpers)
    presenter = -> { Bot::Presenters::PhotoGiftPresenter.new(draft, @owner, context) }
    assert_includes presenter.call.text, I18n.t("bot.photo_gift.recognizing")

    travel 3.minutes
    assert_includes presenter.call.text, I18n.t("bot.photo_gift.card_hint", list: "").split(". ").last
  end

  test "a list picked with the photo saves the gift on its own and edits the same message" do
    draft = start
    draft.update!(result: draft.result.merge("intent" => "save", "screen_message_id" => 555, "screen_photo" => true))
    @reader.stubs(:call).returns(Result.new(title: "Ботинки BOSS", price: BigDecimal("20990"), description: "Детали: 43"))

    assert_difference("@list.items.count") { recognize(draft.id, draft.version) }

    item = @list.items.last
    assert_equal [ "Ботинки BOSS", BigDecimal("20990"), "photo-large" ], [ item.title, item.price, item.photo_file_id ]
    assert_equal "saved", draft.reload.status
    assert_empty @sent
    assert_equal 555, @edited.last[:message_id]
    assert_includes @edited.last[:text], "Ботинки BOSS"
    assert_includes @edited.last[:text], "Birthday"
    buttons = @edited.last[:reply_markup].inline_keyboard.flatten.map(&:callback_data)
    assert_equal [ "open_list:#{@list.id}", "open_item:#{item.id}", "pgu:#{draft.id}", "main_menu" ], buttons
  end

  test "without a chosen list the review replaces the same message, or comes anew" do
    draft = start
    draft.update!(result: draft.result.merge("screen_message_id" => 555))
    @reader.stubs(:call).returns(Result.new(title: "Лампа", price: nil, description: nil))
    @api.stubs(:edit_message_text).raises(Telegram::Bot::Exceptions::ResponseError.new(response: stub(status: 400, body: {}.to_json)))

    assert_no_difference("Item.count") { recognize(draft.id, draft.version) }
    assert_equal "ready", draft.reload.status
    assert_includes @sent.last[:text], "Лампа"
  end

  test "a chosen list deleted meanwhile falls back to the review" do
    draft = start
    draft.update!(result: draft.result.merge("intent" => "save"))
    @reader.stubs(:call).with { @list.destroy!; true }.returns(Result.new(title: "Лампа", price: nil, description: nil))

    assert_no_difference("Item.count") { recognize(draft.id, draft.version) }
    assert_equal "ready", draft.reload.status
    assert_includes @sent.last[:text], "Лампа"
  end

  test "a list picked while the model reads reuses the answer and saves once" do
    draft = start
    version = draft.version
    @reader.expects(:call).once.with do
      draft.reload.choose_destination!(@list.id, expected_version: draft.version)
      true
    end.returns(Result.new(title: "Лампа", price: BigDecimal("990"), description: nil))

    assert_difference("@list.items.count", 1) do
      PhotoGiftRecognitionJob.perform_now(draft.id, version)
      # The job queued by the list choice finds its version already taken
      3.times { perform_enqueued_jobs(only: [ PhotoGiftRecognitionJob, PhotoGiftReviewJob, PhotoGiftAutoSaveJob ]) }
    end
    assert_equal "saved", draft.reload.status
    assert_includes @sent.last[:text], "Лампа"
    assert_equal 1, AiCall.count
  end

  test "a newer version waits while an earlier job is still reading" do
    draft = start
    draft.update!(result: draft.result.merge("claimed_version" => draft.version, "claimed_at" => Time.current.iso8601))
    draft.reload.choose_destination!(@list.id, expected_version: draft.version)
    @reader.expects(:call).never

    assert_enqueued_jobs(1, only: PhotoGiftRecognitionJob) { PhotoGiftRecognitionJob.perform_now(draft.id, draft.reload.version) }
    later = enqueued_jobs.last
    assert_equal [ draft.id, draft.version ], later[:args]
    assert_operator Time.zone.parse(later["scheduled_at"]), :>, 10.seconds.from_now

    travel 3.minutes
    @reader.unstub(:call)
    @reader.expects(:call).once.returns(Result.new(title: "Лампа", price: nil, description: nil))
    recognize(draft.id, draft.version)
    assert_equal "saved", draft.reload.status, "an earlier job that died doesn't block the work"
  end

  test "a list picked after recognition saves the gift on its own too" do
    draft = start
    @reader.stubs(:call).returns(Result.new(title: "Лампа", price: nil, description: nil))
    recognize(draft.id, draft.version)
    assert_equal "ready", draft.reload.status

    assert_difference("@list.items.count", 1) do
      perform_enqueued_jobs(only: [ PhotoGiftAutoSaveJob, PhotoGiftReviewJob ]) do
        draft.update!(result: draft.result.merge("intake_open" => true))
        draft.choose_destination!(@list.id, expected_version: draft.version)
      end
    end
    assert_equal "saved", draft.reload.status
  end

  test "a version taken over by a job that died is read after the deadline" do
    draft = start
    draft.update!(result: draft.result.merge("claimed_version" => draft.version, "claimed_at" => 3.minutes.ago.iso8601))
    @reader.expects(:call).once.returns(Result.new(title: "Лампа", price: nil, description: nil))

    recognize(draft.id, draft.version)
    assert_equal "ready", draft.reload.status
  end

  test "a finished version is not read again" do
    draft = start
    draft.update!(result: draft.result.merge("claimed_version" => draft.version))
    @reader.expects(:call).never
    recognize(draft.id, draft.version)
  end

  test "the first consent from any screen reads every waiting photo" do
    @owner.update!(photo_ai_consented_at: nil)
    waiting = 2.times.map do |i|
      PhotoGiftDraft.start!(@owner, chat_id: @owner.telegram_id, message_id: 900 + i, file_id: "f#{i}",
        file_unique_id: "u#{i}", photo_file_id: "p#{i}", media_kind: "photo", media_status: "ready")
    end
    assert_equal %w[awaiting_consent awaiting_consent], waiting.map { |d| d.reload.status }

    assert_enqueued_jobs(2, only: PhotoGiftRecognitionJob) { @owner.update!(photo_ai_consented_at: Time.current) }
    assert_equal %w[pending pending], waiting.map { |d| d.reload.status }
  end

  test "a finishing job releases only its own claim" do
    draft = start
    version = draft.version
    @reader.expects(:call).with do
      # Its claim expired and another job took over meanwhile
      draft.reload.update!(result: draft.result.merge("claimed_at" => Time.current.iso8601, "claimed_by" => "other-job"))
      true
    end.returns(nil)

    recognize(draft.id, version)
    assert_equal [ Time.current.iso8601.first(16), "other-job" ], [ draft.reload.result["claimed_at"].first(16), draft.result["claimed_by"] ]
  end

  test "auto-save stops when the feature is switched off" do
    draft = start
    draft.update!(status: "ready", result: draft.result.merge("intent" => "save", "title" => "Лампа"))
    ENV["PHOTO_GIFTS_ENABLED"] = "false"
    assert_no_difference("Item.count") { PhotoGiftAutoSaveJob.perform_now(draft.id, draft.version) }
  end

  test "a retried edit that already went through sends no second card" do
    draft = start
    draft.update!(result: draft.result.merge("screen_message_id" => 555, "screen_photo" => true))
    @reader.stubs(:call).returns(Result.new(title: "Лампа", price: nil, description: nil))
    @api.stubs(:edit_message_caption).raises(Telegram::Bot::Exceptions::ResponseError.new(
      response: stub(status: 400, body: { ok: false, error_code: 400, description: "Bad Request: message is not modified" }.to_json)
    ))

    recognize(draft.id, draft.version)
    assert_empty @sent
  end
end
