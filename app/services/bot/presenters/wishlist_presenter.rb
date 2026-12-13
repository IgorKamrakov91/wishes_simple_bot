# frozen_string_literal: true

module Bot
  module Presenters
    class WishlistPresenter < BasePresenter
      PER_PAGE = 5
      TITLE_LIMIT = 32
      # Colors stay for actions: green is "Reserve", red is "Delete". The
      # guest's own reservations are blue, taken gifts have no color and a ✓
      MY_RESERVATION_STYLE = "primary"

      object_name :wishlist

      attr_reader :page

      def self.page_of(index)
        index / PER_PAGE
      end

      # Opens the chat picker; the chosen chat gets the list card from Inline
      def self.send_to_friend_button(context, wishlist)
        context.inline_btn(I18n.t("bot.buttons.send_to_friend"), nil,
                           switch_inline_query_chosen_chat: {
                             query: Inline.share_query(wishlist),
                             allow_user_chats: true,
                             allow_group_chats: true
                           })
      end

      def self.copy_link_button(context, wishlist)
        context.inline_btn(I18n.t("bot.buttons.share"), nil, copy_text: { text: context.share_link(wishlist) })
      end

      def initialize(wishlist, user, context, page: 0, budget: nil)
        super(wishlist, user, context)
        @guest_selection = GuestList.new(wishlist, budget: budget) unless owner?
        @page = page.clamp(0, total_pages - 1)
      end

      def text
        [ header, body, budget_hint ].compact.join("\n\n")
      end

      def keyboard
        rows = page_items.map { |item| [ item_button(item) ] }
        rows << pager_row if total_pages > 1 && pager_row.any?

        if owner?
          rows << [ add_gift_button ]
          if GiftSuggestion.enabled?
            label = t("bot.gift_ideas.button")
            rows << [ context.inline_btn(label, "gift_ideas:#{wishlist.id}") ]
            recent = GiftSuggestion.latest_ready_for(user, wishlist)
            rows << [ context.inline_btn(t("bot.gift_ideas.recent"), "show_gift_ideas:#{recent.id}") ] if recent
          end
          rows << [
            send_to_friend_button,
            self.class.copy_link_button(context, wishlist)
          ]
          rows << [
            context.inline_btn(t("bot.buttons.back_to_lists"), ListCollectionPresenter.back_callback(wishlist, user, shared: false)),
            context.inline_btn(t("bot.buttons.list_settings"), "list_settings:#{wishlist.id}")
          ]
        else
          rows << [ context.inline_btn(t("bot.guest_budget.button", budget: @guest_selection.label), @guest_selection.menu_callback(page)) ] if items.any?
          row = [ context.inline_btn(t("bot.buttons.back_to_shared_lists"), ListCollectionPresenter.back_callback(wishlist, user, shared: true)) ]
          # A guest without lists of their own is one tap away from making one
          row << context.inline_btn(t("bot.buttons.create_own_list"), "create_first_list") unless user.wishlists.exists?
          rows << row
        end

        context.build_keyboard(rows)
      end

      private

      def add_gift_button
        if items.empty? && user.onboarding?
          context.inline_btn(t("bot.buttons.add_first_gift"), "first_gift:#{wishlist.id}", style: "primary")
        else
          context.inline_btn(t("bot.buttons.add_item"), "add_item:#{wishlist.id}", style: "primary")
        end
      end

      def send_to_friend_button
        self.class.send_to_friend_button(context, wishlist)
      end

      def header
        lines = []
        lines << t("bot.screens.list.shared_by", owner: wishlist.owner_link) unless owner?
        lines << "🎁 <b>#{escape_html(wishlist.title)}</b>"
        lines << progress_line if items.any?
        lines.join("\n")
      end

      # Dots count gifts, not money or percent: a reservation is not a
      # received gift
      def progress_line
        reserved = wishlist.reserved_items_count
        line = +"#{progress_dots(reserved, items.size)}  "
        line << t("bot.screens.list.progress", reserved: reserved, total: items.size)
        line << " · #{t('bot.screens.list.page', page: page + 1, total: total_pages)}" if total_pages > 1
        line
      end

      def body
        if items.empty?
          owner? ? t("bot.screens.list.owner_empty") : t("bot.screens.list.guest_empty")
        elsif !owner? && visible_items.empty?
          t("bot.guest_budget.empty")
        elsif !owner? && items.any?(&:reserved?)
          t("bot.screens.list.legend")
        end
      end

      # The ★ and ✓ marks carry the status in clients that ignore button colors
      def item_button(item)
        options = reserved_by_me?(item) ? { style: MY_RESERVATION_STYLE } : {}
        data = owner? ? "open_item:#{item.id}" : @guest_selection.item_callback(item.id)
        context.inline_btn(item_label(item), data, **options)
      end

      def item_label(item)
        label = +""
        if reserved_by_me?(item) then label << "★ "
        elsif item.reserved? then label << "✓ "
        end
        label << item.title.to_s.truncate(TITLE_LIMIT)
        label << " · #{format_price(item.price)}" if item.price.present?
        label
      end

      def reserved_by_me?(item)
        !owner? && item.reserved_by?(user)
      end

      # Only the steps that exist; the page number is in the text
      def pager_row
        @pager_row ||= [
          (context.inline_btn(t("bot.buttons.prev_page"), page_callback(page - 1)) if page.positive?),
          (context.inline_btn(t("bot.buttons.next_page"), page_callback(page + 1)) if page < total_pages - 1)
        ].compact
      end

      def items
        wishlist.items
      end

      def page_items
        visible_items.slice(page * PER_PAGE, PER_PAGE) || []
      end

      def total_pages
        [ (visible_items.size.to_f / PER_PAGE).ceil, 1 ].max
      end

      def visible_items
        owner? ? items.to_a : @guest_selection.items
      end

      def page_callback(number)
        owner? ? "list_page:#{wishlist.id}:#{number}" : @guest_selection.page_callback(number)
      end

      def budget_hint
        return if owner? || items.empty? || @guest_selection.budget == "a"

        t("bot.guest_budget.hint", budget: @guest_selection.label, count: visible_items.size)
      end

      def owner?
        wishlist.user_id == user.id
      end
    end
  end
end
