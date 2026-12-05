require "test_helper"
require "mocha/minitest"

class BotPresentersPhotoGiftPresenterTest < ActiveSupport::TestCase
  setup do
    @owner = User.create!(telegram_id: 97931, first_name: "Owner", photo_ai_consented_at: Time.current)
    @list = @owner.wishlists.create!(title: "Birthday")
    @draft = @owner.photo_gift_drafts.build(wishlist: @list, status: "ready", media_status: "ready",
      expires_at: 1.day.from_now, result: { "title" => "Lamp" })
    @context = Bot::Context.new(bot: mock("TelegramBot"), user: @owner, source: mock("Source"))
  end

  test "product links are clickable with a compact host label in both locales" do
    %i[ru en].each do |locale|
      I18n.with_locale(locale) do
        text = card("https://www.example.com/gift?size=large&color=red")
        assert_includes text, '🔗 <a href="https://www.example.com/gift?size=large&amp;color=red">example.com</a>'
        caption, parse_mode = Bot::Context.caption(text)
        assert_equal "HTML", parse_mode
        assert_includes caption, '<a href="'
      end
    end
  end

  test "non ASCII product paths use the same browser safe URL as saved gifts" do
    assert_includes card("https://example.com/лампа"),
      '<a href="https://example.com/%D0%BB%D0%B0%D0%BC%D0%BF%D0%B0">example.com</a>'
  end

  test "unsafe legacy links remain escaped text rather than clickable HTML" do
    text = card('javascript:alert("<gift>")')
    refute_includes text, "<a href="
    assert_includes text, "🔗 javascript:alert(&quot;&lt;gift&gt;&quot;)"
  end

  test "drafts without a product URL omit the link line" do
    refute_includes card(nil), "🔗"
  end

  private

  def card(url)
    @draft.result = @draft.result.merge("url" => url)
    Bot::Presenters::PhotoGiftPresenter.new(@draft, @owner, @context).text
  end
end
