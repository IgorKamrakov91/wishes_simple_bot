require "test_helper"
require "mocha/minitest"

class NotificationJobTest < ActiveJob::TestCase
  setup do
    @previous_token = ENV["TELEGRAM_BOT_TOKEN"]
    ENV["TELEGRAM_BOT_TOKEN"] = "local-notification-test"
    @guest = User.create!(telegram_id: 73001, first_name: "Guest", notify_own_reservations: true)
    @wishlist = @guest.wishlists.create!(title: "Birthday")
    @details = { "wishlist_id" => @wishlist.id, "title" => "Puzzle", "list" => "Birthday" }
    @api = mock("TelegramApi")
    Telegram::Bot::Client.stubs(:new).returns(stub(api: @api))
  end

  teardown do
    ENV["TELEGRAM_BOT_TOKEN"] = @previous_token
  end

  def arguments
    [ @guest.telegram_id, "own_reserved", @details, "ru" ]
  end

  def response_error(code, **extra)
    body = { "ok" => false, "error_code" => code, "description" => "Delivery failed" }.merge(extra.stringify_keys)
    Telegram::Bot::Exceptions::ResponseError.new(response: stub(status: code, body: body.to_json))
  end

  test "delivery uses the captured locale and sends to the recipient" do
    text = I18n.with_locale(:ru) { I18n.t("bot.notifications.own_reserved", **@details.symbolize_keys) }
    @api.expects(:send_message).once.with { |params| params[:chat_id] == @guest.telegram_id && params[:text] == text }

    I18n.with_locale(:en) { NotificationJob.perform_now(*arguments) }
  end

  test "links in list names do not generate notification previews" do
    @details["list"] = "https://example.com/list"
    sent = nil
    @api.expects(:send_message).once.with { |params| sent = params; true }

    NotificationJob.perform_now(*arguments)

    assert_includes sent[:text], @details["list"]
    assert sent[:link_preview_options]&.is_disabled
  end

  test "legacy owner jobs do not reveal or link directly to the gift" do
    @details = @details.merge("item_id" => 7, "reserver" => "Secret guest")
    %w[en ru].product(%w[own_reserved own_released]).each do |locale, kind|
      sent = nil
      @api.expects(:send_message).once.with { |params| sent = params; true }

      NotificationJob.perform_now(@guest.telegram_id, kind, @details, locale)

      assert_includes sent[:text], @details["list"]
      refute_includes sent[:text], @details["title"]
      refute_includes sent[:text], @details["reserver"]
      buttons = sent[:reply_markup].inline_keyboard.flatten
      assert_equal [ "open_list:#{@wishlist.id}", "settings" ], buttons.map(&:callback_data)
      assert_equal I18n.t("bot.buttons.open_list", locale: locale), buttons.first.text
    end
  end

  test "a friend's notification still opens the gift and settings" do
    friend = User.create!(telegram_id: 73002, notify_friend_reservations: true)
    @wishlist.admit!(friend)
    sent = nil
    @api.expects(:send_message).once.with { |params| sent = params; true }

    NotificationJob.perform_now(friend.telegram_id, "friend_reserved", @details.merge("item_id" => 7, "owner" => "Guest"), "ru")

    assert_includes sent[:text], @details["title"]
    assert_equal [ "open_item:7", "settings" ], sent[:reply_markup].inline_keyboard.flatten.map(&:callback_data)
  end

  test "a recipient who deleted their account is skipped" do
    @guest.destroy!
    Telegram::Bot::Client.expects(:new).never

    assert_no_enqueued_jobs { NotificationJob.perform_now(*arguments) }
  end

  test "a blocked bot is not retried" do
    @api.expects(:send_message).once.raises(response_error(403))

    assert_no_enqueued_jobs { NotificationJob.perform_now(*arguments) }
  end

  test "temporary network errors are retried in the notification queue" do
    @api.expects(:send_message).once.raises(Faraday::TimeoutError)

    travel_to Time.utc(2026, 11, 4, 12) do
      assert_enqueued_with(job: NotificationJob, args: arguments, queue: "notifications", at: 30.seconds.from_now) do
        NotificationJob.perform_now(*arguments)
      end
    end
  end

  test "Telegram rate limits use its retry_after delay" do
    @api.expects(:send_message).once.raises(response_error(429, parameters: { "retry_after" => 90 }))

    travel_to Time.utc(2026, 11, 4, 12) do
      assert_enqueued_with(job: NotificationJob, args: arguments, at: 90.seconds.from_now) do
        NotificationJob.perform_now(*arguments)
      end
    end
  end

  test "delivery stops after three attempts" do
    @api.expects(:send_message).once.raises(Faraday::TimeoutError)
    job = NotificationJob.new(*arguments)
    job.executions = 2

    assert_no_enqueued_jobs do
      assert_raises(Faraday::TimeoutError) { job.perform_now }
    end
  end
end
