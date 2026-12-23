# frozen_string_literal: true

require "cgi"

module Bot
  module Callbacks
    class WishlistHandler < BaseHandler
      def main_menu
        name = escape_html(user.first_name.presence || user.full_name)
        lists = user.wishlists.count
        shared = user.viewed_wishlists.distinct.count
        inbox_count = PhotoGiftDraft.enabled? ? user.photo_gift_drafts.active.count : 0
        inbox_rows = inbox_count.positive? ? [ [ inline_btn(I18n.t("bot.photo_gift.inbox", count: inbox_count), "pgi:0") ] ] : []

        # A newcomer gets how it works and one next step instead of zero counters
        if lists.zero? && shared.zero? && !InputPrompt.new(context).active?
          keyboard = context.build_keyboard([
            [ context.inline_btn(I18n.t("bot.buttons.create_first_list"), "create_first_list", style: "primary") ],
            [ context.inline_btn(I18n.t("bot.demo.button"), "demo") ],
            *inbox_rows
          ])
          return context.render(I18n.t("bot.screens.main.welcome", name: name), keyboard)
        end

        lines = [ I18n.t("bot.screens.main.greeting", name: name) ]
        if lists.positive?
          items = Item.joins(:wishlist).where(wishlists: { user_id: user.id }).count
          lines << I18n.t("bot.screens.main.own", lists: lists, items: items)
        end
        lines << I18n.t("bot.screens.main.shared", shared: shared) if shared.positive?
        lines << reservations_line if reservations_line
        # Counters read as one block under the greeting
        lines = [ lines.first, lines.drop(1).join("\n") ].reject(&:blank?)
        lines << I18n.t("bot.screens.main.own_hint") if lists.zero?

        # A newcomer who left before the first gift picks up where they stopped:
        # the gift being typed, or else the empty list
        prompt = InputPrompt.new(context)
        draft = prompt.onboarding_draft?
        empty_list = user.wishlists.where.missing(:items).order(id: :desc).first if !draft && lists.positive? && user.onboarding?
        lines << I18n.t("bot.screens.main.first_gift_hint", list: escape_html(empty_list.title.to_s.truncate(Wishlist::TITLE_LIMIT))) if empty_list
        first_gift_row = [ context.inline_btn(I18n.t("bot.buttons.add_first_gift"), "first_gift:#{empty_list.id}", style: "primary") ] if empty_list

        lines = [ prompt.with_input_note(lines.first), *lines.drop(1) ] if draft

        create_label, create_action = lists.zero? ? %w[create_first_list create_first_list] : %w[create_list new_list]

        keyboard = context.build_keyboard([
          *inbox_rows,
          *(draft ? prompt.resume_rows : []),
          *([ first_gift_row ] if first_gift_row),
          [
            context.inline_btn(I18n.t("bot.buttons.my_lists"), "show_lists"),
            context.inline_btn(I18n.t("bot.buttons.shared_lists"), "show_shared_lists")
          ],
          [
            context.inline_btn(I18n.t("bot.screens.reservations.title"), "show_reservations"),
            context.inline_btn(I18n.t("bot.buttons.settings"), "settings"),
            context.inline_btn(I18n.t("bot.buttons.help"), "help")
          ],
          # One highlighted next step: the first gift while it is missing
          [ context.inline_btn(I18n.t("bot.buttons.#{create_label}"), create_action, **(first_gift_row || draft ? {} : { style: "primary" })) ]
        ])

        context.render(lines.join("\n\n"), keyboard)
      end

      def show_lists(page = 0)
        presenter = Presenters::ListCollectionPresenter.new(user, context, page: page)
        context.render(presenter.text, presenter.keyboard)
      end

      def show_lists_after_deletion(wishlist_id)
        show_lists(Presenters::ListCollectionPresenter.page_for(wishlist_id, user, shared: false))
      end

      def show_shared_lists(page = 0)
        presenter = Presenters::ListCollectionPresenter.new(user, context, shared: true, page: page)
        context.render(presenter.text, presenter.keyboard)
      end

      # A ready name from the buttons. Only while the list name is awaited, so
      # a repeated or late press can't make a second list.
      def create_quick_list(key)
        return unless ListPresets::KEYS.include?(key)

        created = StateHandler.new(context).create_list_named(ListPresets.title(key))
        return if created

        context.notice = I18n.t("bot.messages.button_outdated")
        InputPrompt.new(context).active? ? InputPrompt.new(context).render : main_menu
      end

      def create_list_prompt
        user.start_creating_list!
        InputPrompt.new(context).render
      end

      # First-list shortcuts may outlive the card that offered them.
      def create_first_list
        user.with_lock do
          user.start_creating_list! if user.bot_state.blank? && !user.wishlists.exists?
        end

        prompt = InputPrompt.new(context)
        prompt.active? ? prompt.render : show_lists
      end

      def rename_list_prompt(wishlist_id)
        user.wishlists.find(wishlist_id)
        user.start_renaming_list!(wishlist_id: wishlist_id)
        InputPrompt.new(context).render
      end

      def list_settings(wishlist_id)
        wishlist = user.wishlists.find(wishlist_id)

        keyboard = context.build_keyboard([
          [ context.inline_btn(I18n.t("bot.buttons.rename_list"), "rename_list:#{wishlist.id}") ],
          [ context.inline_btn(I18n.t("bot.buttons.delete_list"), "confirm_delete_list:#{wishlist.id}", style: "danger") ],
          [ context.inline_btn(I18n.t("bot.buttons.back_to_list"), "open_list:#{wishlist.id}") ]
        ])

        context.render(I18n.t("bot.screens.list_settings.text", title: escape_html(wishlist.title)), keyboard)
      end

      def confirm_delete_list(wishlist_id)
        wishlist = user.wishlists.find(wishlist_id)

        keyboard = context.build_keyboard([
          [
            context.inline_btn(I18n.t("bot.buttons.confirm_delete"), "delete_list:#{wishlist.id}", style: "danger"),
            context.inline_btn(I18n.t("bot.buttons.cancel"), "list_settings:#{wishlist.id}")
          ]
        ])

        context.render(I18n.t("bot.screens.list_settings.confirm_delete", title: escape_html(wishlist.title)), keyboard)
      end

      def delete_list(wishlist_id)
        wishlist = user.wishlists.find(wishlist_id)
        wishlist.destroy!
        UpdateDelivery.record_result("list_deleted", wishlist.id)

        context.notice = I18n.t("bot.messages.list_deleted")
        show_lists_after_deletion(wishlist.id)
      end

      def open_list(wishlist_id, page = nil, budget = nil)
        wishlist = Wishlist.accessible_to(user).includes(:items, :user).find(wishlist_id)
        UpdateDelivery.record_view("list_view", wishlist.id)

        page ||= GuestList.page_from_callback(context.callback_data) || 0
        budget ||= context.guest_budget
        presenter = Presenters::WishlistPresenter.new(wishlist, user, context, page: page, budget: budget)
        context.render(presenter.text, presenter.keyboard)
      end

      def open_shared_list(wishlist_id)
        open_list(wishlist_id)
      end

      # Only the owner previews: a guest already sees the real thing
      def guest_preview(wishlist_id, page = 0)
        wishlist = user.wishlists.includes(:items, :user).find(wishlist_id)
        presenter = Presenters::GuestPreviewPresenter.new(wishlist, user, context, page: page)
        context.render(presenter.text, presenter.keyboard)
      end

      def preview_tap
        context.notice = I18n.t("bot.screens.guest_preview.tap")
      end

      private

      def reservations_line
        return @reservations_line if defined?(@reservations_line)

        reservations = Presenters::ReservationsPresenter.scope_for(user)
        total = reservations.count
        @reservations_line = if total.zero?
          nil
        elsif (unbought = reservations.where(purchased_at: nil).count).positive?
          I18n.t("bot.screens.main.reservations_unbought", number: total, unbought: unbought)
        else
          I18n.t("bot.screens.main.reservations", number: total)
        end
      end
    end
  end
end
