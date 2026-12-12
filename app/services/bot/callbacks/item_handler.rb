# frozen_string_literal: true

module Bot
  module Callbacks
    class ItemHandler < BaseHandler
      def show_photo(item_id)
        raise ActiveRecord::RecordNotFound unless PhotoGiftDraft.enabled?

        item = Item.accessible_to(user).find(item_id)
        raise ActiveRecord::RecordNotFound if item.photo_file_id.blank?

        UpdateDelivery.record_view("item_photo", item.id)
        context.send_photo(item.photo_file_id)
      end

      def show_item(item_id, reservations_page: nil, reservation_confirmed: false)
        scope = reservations_page.nil? ? Item.accessible_to(user) : Presenters::ReservationsPresenter.scope_for(user)
        item = scope.includes(wishlist: :user).find(item_id)
        UpdateDelivery.record_view("item_view", item.id)
        presenter = Presenters::ItemPresenter.new(item, user, context, reservations_page: reservations_page,
          budget: context.guest_budget, reservation_confirmed: reservation_confirmed)
        context.render(presenter.text, presenter.keyboard, link_preview_options: presenter.link_preview_options)
      end

      # An old first-gift button must not replace a draft that's already open.
      def first_gift_prompt(wishlist_id)
        wishlist = user.wishlists.find(wishlist_id)
        user.with_lock do
          if user.bot_state.blank?
            if user.onboarding? && !wishlist.items.exists?
              user.update!(bot_state: "adding_item", bot_payload: { "wishlist_id" => wishlist.id, "first_item" => true })
            else
              user.start_adding_item!(wishlist_id: wishlist.id)
            end
          end
        end
        InputPrompt.new(context).render
      end

      def add_item_prompt(wishlist_id)
        wishlist = user.wishlists.find(wishlist_id)
        user.with_lock do
          prompt = InputPrompt.new(context)
          user.start_adding_item!(wishlist_id: wishlist.id) unless prompt.adding_item_to?(wishlist.id)
        end
        InputPrompt.new(context).render
      end

      def edit_item_menu(item_id)
        item = user.items.find(item_id)

        buttons = Item::EDITABLE_FIELDS.map do |field|
          context.inline_btn(I18n.t("bot.fields.#{field}"), "edit_item_field:#{field}:#{item.id}")
        end
        keyboard = context.build_keyboard([
          *buttons.each_slice(2).to_a,
          [ context.inline_btn(I18n.t("bot.buttons.back"), "open_item:#{item.id}") ]
        ])

        context.render(I18n.t("bot.messages.what_to_edit", title: escape_html(item.title)), keyboard)
      end

      def edit_item_field_prompt(field, item_id)
        item = user.items.find(item_id)
        return context.send_text(I18n.t("bot.messages.error")) unless Item::EDITABLE_FIELDS.include?(field)

        user.update!(
          bot_state: "editing_item",
          bot_payload: { item_id: item.id, field: field }
        )
        InputPrompt.new(context).render
      end

      # Removes an optional value, in place of typing "-"
      def clear_item_field(field, item_id)
        item = user.items.find(item_id)
        return unless Item::OPTIONAL_FIELDS.include?(field)

        item.update!(field => nil)
        UpdateDelivery.record_result("gift_updated", item.id)
        context.notice = I18n.t("bot.messages.field_cleared")
        show_item(item.id)
      end

      # Saves the gift being added without a link. The button carries the
      # draft id, so a button left from an earlier gift can't save this one.
      def skip_item_url(draft_id = nil)
        user.with_lock do
          if current_draft?(draft_id.to_s.presence)
            StateHandler.new(context).save_item_without_link
          else
            context.notice = I18n.t("bot.messages.button_outdated")
          end
        end
      end

      def reserve_item(item_id, reservation_version)
        item = Item.accessible_to(user).find(item_id)
        wishlist = item.wishlist
        confirmed = false

        if wishlist.user_id == user.id
          context.notice = I18n.t("bot.messages.cannot_reserve_own")
        elsif item.reserve_for!(user, expected_version: reservation_version)
          UpdateDelivery.record_result("reserved", item.id)
          context.notice = I18n.t("bot.messages.reserved_notice")
          confirmed = true
          ReservationNotifier.reserved(item, by: user)
        elsif item.reserved_by?(user)
          UpdateDelivery.record_result("reserved", item.id)
          context.notice = I18n.t("bot.messages.reserved_notice")
          confirmed = true
        elsif item.reserved_by_other?(user)
          context.notice = I18n.t("bot.messages.already_reserved")
        else
          context.notice = I18n.t("bot.messages.reservation_changed")
        end

        show_item(item.id, reservation_confirmed: confirmed)
      end

      def unreserve_item(item_id, reservation_version, reservations_page = nil)
        item = Item.accessible_to(user).find(item_id)
        wishlist = item.wishlist

        if wishlist.user_id == user.id
          context.notice = I18n.t("bot.messages.cannot_reserve_own")
        elsif item.release_for!(user, expected_version: reservation_version)
          UpdateDelivery.record_result("released", item.id)
          context.notice = I18n.t("bot.messages.unreserved_notice")
          ReservationNotifier.released(item, by: user)
        elsif !item.reserved?
          UpdateDelivery.record_result("released", item.id)
          context.notice = I18n.t("bot.messages.unreserved_notice")
        elsif item.reserved_by_other?(user)
          context.notice = I18n.t("bot.messages.already_reserved")
        else
          context.notice = I18n.t("bot.messages.reservation_changed")
        end

        if reservations_page
          ReservationsHandler.new(context).show_reservations(reservations_page)
        else
          show_item(item.id)
        end
      end

      # Asks before releasing a gift the guest has marked as bought. Nothing
      # changes here; "Yes" is the usual release button with the same version.
      def confirm_release(item_id, reservation_version, reservations_page = nil)
        scope = reservations_page.nil? ? Item.accessible_to(user) : Presenters::ReservationsPresenter.scope_for(user)
        item = scope.find(item_id)
        unless item.reserved_by?(user) && item.reservation_version == reservation_version
          context.notice = I18n.t("bot.messages.reservation_changed")
          return show_item(item.id, reservations_page: reservations_page)
        end

        release, back = if reservations_page
          [ "release_book:#{item.id}:#{reservation_version}:#{reservations_page}", "open_booked_item:#{item.id}:#{reservations_page}" ]
        elsif context.guest_budget
          [ "gu:#{item.id}:#{reservation_version}:#{context.guest_budget}", "gi:#{item.id}:#{context.guest_budget}" ]
        else
          [ "unreserve_item:#{item.id}:#{reservation_version}", "open_item:#{item.id}" ]
        end
        keyboard = context.build_keyboard([
          [
            context.inline_btn(I18n.t("bot.buttons.confirm_release"), release, style: "danger"),
            context.inline_btn(I18n.t("bot.buttons.cancel"), back)
          ]
        ])
        context.render(I18n.t("bot.messages.confirm_release_purchased", title: escape_html(item.title)), keyboard)
      end

      # Old toggle buttons do not encode whether the user intended to reserve
      # or release. Refresh them into explicit actions without changing data.
      # "Already bought" on the guest's own reservation: reminders leave the
      # gift out. Each button writes an explicit value, so a repeated press
      # can't flip it back.
      def mark_purchased(item_id, reservation_version, value, reservations_page = nil)
        item = Item.accessible_to(user).find(item_id)
        purchased = value == 1
        context.notice = if item.mark_purchased_by!(user, purchased, expected_version: reservation_version)
          UpdateDelivery.record_result(purchased ? "purchased" : "unpurchased", item.id)
          I18n.t(purchased ? "bot.messages.purchased_notice" : "bot.messages.not_purchased_notice")
        else
          I18n.t("bot.messages.button_outdated")
        end

        if reservations_page && !item.reserved_by?(user)
          ReservationsHandler.new(context).show_reservations(reservations_page)
        else
          # Bought gifts move after the ones still to buy, so "back" goes to
          # the page where the gift is now
          reservations_page &&= Presenters::ReservationsPresenter.page_for(item, user)
          show_item(item.id, reservations_page: reservations_page)
        end
      end

      # The owner's "Gift received" on a reserved gift: thank the giver, put
      # the gift back in the list or delete it. Nothing changes until one of
      # them is pressed.
      def gift_received(item_id, reservation_version)
        item = user.items.find(item_id)
        unless item.reserved? && item.reservation_version == reservation_version
          context.notice = I18n.t("bot.messages.reservation_changed")
          return show_item(item.id)
        end

        render_received_menu(item)
      end

      # The bot passes the thanks on, so the owner still doesn't learn who
      # reserved the gift. Buttons on older cards land here too.
      def thank_reserver(item_id, reservation_version)
        item = user.items.find(item_id)
        context.notice = if item.thank_reserver!(expected_version: reservation_version)
          UpdateDelivery.record_result("thanked", item.id)
          ReservationNotifier.thanked(item)
          I18n.t("bot.messages.thanked_notice")
        elsif item.thanked? && item.reservation_version == reservation_version
          UpdateDelivery.record_result("thanked", item.id)
          I18n.t("bot.messages.thanked_notice")
        else
          I18n.t("bot.messages.reservation_changed")
        end

        if item.reserved? && item.reservation_version == reservation_version
          render_received_menu(item)
        else
          show_item(item.id)
        end
      end

      # The gift becomes free again. The giver is not told: the gift has
      # already been given, and the thanks are the message meant for them.
      def return_item(item_id, reservation_version)
        item = user.items.find(item_id)
        context.notice = if item.return_to_list!(expected_version: reservation_version)
          UpdateDelivery.record_result("returned", item.id)
          I18n.t("bot.messages.returned_notice")
        elsif !item.reserved? && item.reservation_version == reservation_version + 1
          UpdateDelivery.record_result("returned", item.id)
          I18n.t("bot.messages.returned_notice")
        else
          I18n.t("bot.messages.reservation_changed")
        end

        show_item(item.id)
      end

      def toggle_reserve(item_id)
        item = Item.accessible_to(user).find(item_id)
        context.notice = I18n.t("bot.messages.reservation_changed")
        show_item(item.id)
      end

      def confirm_delete_item(item_id)
        item = user.items.find(item_id)

        keyboard = context.build_keyboard([
          [
            context.inline_btn(I18n.t("bot.buttons.confirm_delete"), "delete_item:#{item.id}", style: "danger"),
            context.inline_btn(I18n.t("bot.buttons.cancel"), "open_item:#{item.id}")
          ]
        ])

        context.render(I18n.t("bot.messages.confirm_delete_item", title: escape_html(item.title)), keyboard)
      end

      def delete_item(item_id)
        item = user.items.find(item_id)
        wishlist = item.wishlist
        page = Presenters::WishlistPresenter.page_of(wishlist.items.pluck(:id).index(item.id).to_i)

        item.destroy!
        UpdateDelivery.record_result("gift_deleted", wishlist.id)

        context.notice = I18n.t("bot.messages.item_deleted_success")
        WishlistHandler.new(context).open_list(wishlist.id, page)
      end

      private

      def render_received_menu(item)
        version = item.reservation_version
        rows = []
        rows << [ context.inline_btn(I18n.t("bot.buttons.thank_giver"), "thank_reserver:#{item.id}:#{version}", style: "primary") ] unless item.thanked?
        rows << [ context.inline_btn(I18n.t("bot.buttons.return_to_list"), "return_item:#{item.id}:#{version}") ]
        rows << [ context.inline_btn(I18n.t("bot.buttons.delete_received"), "confirm_delete_item:#{item.id}", style: "danger") ]
        rows << [ context.inline_btn(I18n.t("bot.buttons.back"), "open_item:#{item.id}") ]

        text = [ I18n.t("bot.messages.gift_received", title: escape_html(item.title.to_s.truncate(Item::TITLE_LIMIT))),
                 (I18n.t("bot.screens.item.owner_thanked") if item.thanked?) ].compact.join("\n\n")
        context.render(text, context.build_keyboard(rows))
      end

      # Read under the lock taken in skip_item_url
      def current_draft?(draft_id)
        payload = user.bot_payload || {}
        return false unless user.bot_state == "adding_item_url"

        draft_id ? payload["draft_id"] == draft_id : payload.key?("item_id")
      end
    end
  end
end
