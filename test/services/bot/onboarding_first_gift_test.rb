require "test_helper"
require "mocha/minitest"
require "telegram/bot"

Telegram::Bot::Types::Update

# A newcomer gets to a first saved gift without typing a list name and
# without the link step, then is offered to send the list to a friend
class BotOnboardingFirstGiftTest < ActiveSupport::TestCase
  setup do
    @user = User.create!(telegram_id: 99501, first_name: "New")
    @api = mock("TelegramApi")
    @api.stubs(:answer_callback_query).with { |params| @answer = params; true }
    @bot = stub(api: @api)
    @screens = []
    @api.stubs(:send_message).with { |params| @screens << params; true }
    @api.stubs(:edit_message_text).with { |params| @screens << params; true }
    @message_id = 100
  end

  test "plain first start asks for a list name without creating a list" do
    assert_no_difference("Wishlist.count") { say("/start") }

    assert_equal "creating_list", @user.reload.bot_state
    assert_includes screen[:text], I18n.t("bot.messages.enter_list_name")
    assert_equal Bot::ListPresets.ordered.map { |key| "quick_list:#{key}" } + [ "show_lists" ], callbacks

    assert_difference("Wishlist.count", 1) { say("Мои подарки") }
    assert_equal "Мои подарки", @user.wishlists.sole.title
  end

  test "a repeated plain start keeps the first list name question open" do
    say("/start")
    original_prompt = screen[:text]
    original_callbacks = callbacks

    assert_no_difference("Wishlist.count") { say("/start") }
    assert_equal "creating_list", @user.reload.bot_state
    assert_equal original_prompt, screen[:text]
    assert_equal original_callbacks, callbacks

    assert_difference("Wishlist.count", 1) { say("Список подарков") }
    assert_equal "Список подарков", @user.wishlists.sole.title
  end

  test "a friend's link still opens their list while naming a first list" do
    friend = User.create!(telegram_id: 99503, first_name: "Friend")
    shared = friend.wishlists.create!(title: "Список друга")
    say("/start")

    assert_no_difference("Wishlist.count") { say("/start l_#{shared.share_token}") }

    assert_nil @user.reload.bot_state
    assert_includes screen[:text], shared.title
    assert_includes @user.viewed_wishlists, shared
  end

  test "an unavailable invitation keeps the first gift link and offers to resume" do
    friend = User.create!(telegram_id: 99503, first_name: "Friend")
    private_list = friend.wishlists.create!(title: "Private list")
    list = @user.wishlists.create!(title: "Хотелки")
    press("first_gift:#{list.id}")
    say("https://ozon.ru/t/abc")

    [ "/start l_missingtoken", "/start list_#{private_list.id}" ].each do |command|
      assert_no_difference("Item.count") { say(command) }
      assert_equal "adding_item_title", @user.reload.bot_state
      assert_equal "https://ozon.ru/t/abc", @user.bot_payload["url"]
      assert_includes screen[:text], I18n.t("bot.commands.invitation_unavailable")
      assert_equal %w[resume_input cancel_input main_menu help], callbacks
    end

    refute private_list.has_viewer?(@user)
    press("resume_input")
    assert_difference("Item.count", 1) { say("Плед") }
    assert_equal "https://ozon.ru/t/abc", list.items.sole.url
  end

  test "plain start still takes an existing owner back to the menu" do
    @user.wishlists.create!(title: "Первый")
    press("new_list")
    assert_equal "creating_list", @user.reload.bot_state

    assert_no_difference("Wishlist.count") { say("/start") }
    assert_nil @user.reload.bot_state
    assert_includes callbacks, "show_lists"
  end

  test "the first start flow can be cancelled and later starts show the menu" do
    assert_no_difference("Wishlist.count") do
      say("/start")
      press("show_lists")
      assert_nil @user.reload.bot_state

      say("/start")
    end

    assert_nil @user.reload.bot_state
    assert_equal %w[create_first_list demo], callbacks
  end

  test "the welcome first-list button keeps a draft and does not create another list" do
    press("main_menu")
    shortcut = callbacks.first
    assert_equal "create_first_list", shortcut
    assert_no_difference("Wishlist.count") { press(shortcut) }
    assert_equal "creating_list", @user.reload.bot_state

    say("Хотелки")
    say("https://ozon.ru/t/abc")
    assert_equal "adding_item_title", @user.reload.bot_state
    draft = @user.bot_payload.deep_dup

    assert_no_difference("Wishlist.count") { press(shortcut) }
    assert_equal "adding_item_title", @user.reload.bot_state
    assert_equal draft, @user.bot_payload

    say("Плед")
    assert_equal "https://ozon.ru/t/abc", @user.wishlists.sole.items.sole.url

    assert_no_difference("Wishlist.count") { press(shortcut) }
    assert_nil @user.reload.bot_state
    assert_includes callbacks, "open_list:#{@user.wishlists.sole.id}"
  end

  test "first-list shortcuts from the guest menu and empty collection preserve input" do
    friend = User.create!(telegram_id: 99503, first_name: "Friend")
    friend.wishlists.create!(title: "У друга").admit!(@user)

    shortcuts = %w[main_menu show_lists].map do |screen_callback|
      press(screen_callback)
      button = buttons.find { |b| b.text == I18n.t("bot.buttons.create_first_list") }
      assert_equal "create_first_list", button&.callback_data
      button.callback_data
    end

    press(shortcuts.first)
    assert_equal "creating_list", @user.reload.bot_state
    say("Хотелки")
    say("https://ozon.ru/t/abc")
    draft = @user.reload.bot_payload

    shortcuts.each do |shortcut|
      assert_no_difference("Wishlist.count") { press(shortcut) }
      assert_equal "adding_item_title", @user.reload.bot_state
      assert_equal draft, @user.bot_payload
    end

    say("Плед")
    assert_equal "https://ozon.ru/t/abc", @user.wishlists.sole.items.sole.url

    shortcuts.each do |shortcut|
      assert_no_difference("Wishlist.count") { press(shortcut) }
      assert_nil @user.reload.bot_state
      assert_includes callbacks, "open_list:#{@user.wishlists.sole.id}"
    end

    press("main_menu")
    assert_includes callbacks, "new_list"
    press("show_lists")
    assert_includes callbacks, "new_list"
    press("new_list")
    assert_equal "creating_list", @user.reload.bot_state
  end

  test "New Year comes first in season, Birthday the rest of the year" do
    assert_equal "new_year", Bot::ListPresets.ordered(Date.new(2026, 11, 20)).first
    assert_equal "new_year", Bot::ListPresets.ordered(Date.new(2027, 1, 10)).first
    assert_equal "birthday", Bot::ListPresets.ordered(Date.new(2027, 3, 1)).first
  end

  test "a list name button creates the list once and asks for the first gift" do
    press("new_list")

    assert_difference("Wishlist.count", 1) do
      press("quick_list:new_year")
      press("quick_list:new_year")
    end
    list = @user.wishlists.last
    assert_equal "Новый год", list.title
    assert_equal({ "wishlist_id" => list.id, "first_item" => true }, @user.reload.bot_payload)
    assert_includes screen[:text], "Напиши, что хочешь получить"
    assert_equal I18n.t("bot.messages.button_outdated"), @answer[:text]
  end

  test "a list name button does nothing after the input was cancelled" do
    press("new_list")
    say("/cancel")

    assert_no_difference("Wishlist.count") { press("quick_list:birthday") }
    assert_nil @user.reload.bot_state
  end

  test "a typed name still works" do
    press("new_list")
    say("Мой день")

    assert_equal "Мой день", @user.wishlists.last.title
  end

  test "the first gift is saved right after its name and offers sending the list" do
    press("new_list")
    press("quick_list:wishes")
    list = @user.wishlists.last

    assert_difference("Item.count", 1) { say("Настольная игра") }
    item = list.items.last
    assert_equal "Настольная игра", item.title
    assert_nil @user.reload.bot_state

    assert_includes screen[:text], "первый подарок в списке «Хотелки»"
    share, copy = screen[:reply_markup].inline_keyboard.first
    assert_equal Bot::Inline.share_query(list), share.switch_inline_query_chosen_chat.query
    username = (ENV["BOT_USERNAME"].presence || "PodarkiNeOtdarkiBot").delete_prefix("@")
    assert_equal "https://t.me/#{username}?start=l_#{list.share_token}", copy.copy_text.text
    assert_equal [ "add_item:#{list.id}", "edit_item_field:url:#{item.id}", "open_item:#{item.id}", "open_list:#{list.id}" ], callbacks.compact
  end

  test "a link sent first still asks for the name and keeps the link" do
    press("new_list")
    press("quick_list:wishes")
    say("https://ozon.ru/t/abc")
    assert_equal "adding_item_title", @user.reload.bot_state

    say("Плед")
    item = @user.items.last
    assert_equal "https://ozon.ru/t/abc", item.url
    assert_includes screen[:text], "первый подарок"
    refute_includes callbacks, "edit_item_field:url:#{item.id}"
  end

  test "the first gift confirmation opens its card to add a price without reopening the list" do
    say("/start")
    say("Хотелки")
    say("https://ozon.ru/t/abc")
    say("Плед")
    item = @user.items.sole

    open_gift = buttons.find { |button| button.text == I18n.t("bot.buttons.open_item") }
    assert_equal "open_item:#{item.id}", open_gift.callback_data
    press(open_gift.callback_data)
    assert_includes screen[:text], "Плед"
    assert_includes callbacks, "edit_item:#{item.id}"
    press("edit_item:#{item.id}")
    assert_includes callbacks, "edit_item_field:price:#{item.id}"
    press("edit_item_field:price:#{item.id}")
    assert_no_difference("Item.count") { say("1500") }

    assert_equal 1500, item.reload.price
    assert_equal "https://ozon.ru/t/abc", item.url
    assert_nil @user.reload.bot_state
  end

  test "a newcomer can confirm or replace the store link before naming their gift" do
    list = @user.wishlists.create!(title: "Хотелки")
    press("first_gift:#{list.id}")

    assert_no_difference("Item.count") { say("https://ozon.ru/t/abc?ref=private-value") }
    assert_includes screen[:text], I18n.t("bot.messages.linked_item_store", host: "ozon.ru")
    assert_includes screen[:text], I18n.t("bot.messages.replace_link_hint")
    refute_includes screen[:text], "private-value"

    assert_no_difference("Item.count") { say("https://example.com/new-product") }
    assert_includes screen[:text], I18n.t("bot.messages.linked_item_store", host: "example.com")
    refute_includes screen[:text], "ozon.ru"

    say("/start")
    press("resume_input")
    assert_includes screen[:text], I18n.t("bot.messages.linked_item_store", host: "example.com")
    assert_difference("Item.count", 1) { say("Плед") }
    assert_equal "https://example.com/new-product", list.items.sole.url
  end

  test "after the first gift the regular link step comes back" do
    list = @user.wishlists.create!(title: "Хотелки")
    list.items.create!(title: "Книга")

    press("add_item:#{list.id}")
    say("Лампа")
    assert_equal "adding_item_url", @user.reload.bot_state
  end

  test "the menu offers to continue an empty list until the first gift" do
    list = @user.wishlists.create!(title: "Новый год")
    say("/start")

    assert_includes screen[:text], "«Новый год» пока пустой"
    assert_equal "first_gift:#{list.id}", callbacks.first
    assert_equal "primary", buttons.first.style
    refute_equal "primary", buttons.find { |button| button.callback_data == "new_list" }.style

    press("first_gift:#{list.id}")
    assert_equal({ "wishlist_id" => list.id, "first_item" => true }, @user.reload.bot_payload)
    say("Свеча")
    assert_includes screen[:text], "первый подарок"

    say("/start")
    refute_includes callbacks, "first_gift:#{list.id}"
  end

  test "reopening the first empty list offers the first gift flow" do
    list = @user.wishlists.create!(title: "Новый год")

    press("open_list:#{list.id}")
    assert_equal "first_gift:#{list.id}", callbacks.first
    assert_equal I18n.t("bot.buttons.add_first_gift"), buttons.first.text

    press(callbacks.first)
    assert_includes screen[:text], I18n.t("bot.messages.first_item_prompt", list: list.title)
    assert_difference("Item.count", 1) { say("Лампа") }
    assert_equal "Лампа", list.items.sole.title
  end

  test "repeating the first gift button does not replace the link waiting for a name" do
    list = @user.wishlists.create!(title: "Новый год")
    press("first_gift:#{list.id}")
    say("https://ozon.ru/t/abc")

    press("first_gift:#{list.id}")

    assert_equal "adding_item_title", @user.reload.bot_state
    assert_equal "https://ozon.ru/t/abc", @user.bot_payload["url"]
    say("Плед")
    assert_equal "https://ozon.ru/t/abc", list.items.sole.url
  end

  test "a link waiting for its name survives /start and the menu button" do
    list = @user.wishlists.create!(title: "Хотелки")
    press("first_gift:#{list.id}")
    say("https://ozon.ru/t/abc")

    say("/start")
    assert_equal "adding_item_title", @user.reload.bot_state
    assert_includes screen[:text], I18n.t("bot.commands.input_active")
    assert_equal %w[resume_input cancel_input], callbacks.first(2)
    refute_includes callbacks, "first_gift:#{list.id}"

    press("main_menu")
    assert_equal "adding_item_title", @user.reload.bot_state

    press("resume_input")
    say("Плед")
    assert_equal "https://ozon.ru/t/abc", list.items.sole.url
  end

  test "other commands still end the newcomer's draft" do
    list = @user.wishlists.create!(title: "Хотелки")
    press("first_gift:#{list.id}")
    say("https://ozon.ru/t/abc")

    say("/my")
    assert_nil @user.reload.bot_state
  end

  test "someone else's list can't be continued" do
    other = User.create!(telegram_id: 99502, first_name: "Other").wishlists.create!(title: "Чужой")

    press("first_gift:#{other.id}")
    assert_nil @user.reload.bot_state
  end

  private

  def screen
    @screens.last
  end

  def buttons
    screen[:reply_markup].inline_keyboard.flatten
  end

  def callbacks
    buttons.map(&:callback_data)
  end

  def say(text)
    @message_id += 1
    Bot::Commands.handle(@bot, Telegram::Bot::Types::Message.new(
      message_id: @message_id, date: 1, text: text,
      chat: { id: @user.telegram_id, type: "private" },
      from: { id: @user.telegram_id, is_bot: false, first_name: @user.first_name }
    ))
  end

  def press(data)
    Bot::Callbacks.handle(@bot, Telegram::Bot::Types::CallbackQuery.new(
      id: "onboarding", chat_instance: "chat", data: data,
      from: { id: @user.telegram_id, is_bot: false, first_name: @user.first_name },
      message: { message_id: 7, date: 1, chat: { id: @user.telegram_id, type: "private" }, text: "Screen" }
    ))
  end
end
