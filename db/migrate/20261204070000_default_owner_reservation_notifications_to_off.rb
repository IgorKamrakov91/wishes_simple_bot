class DefaultOwnerReservationNotificationsToOff < ActiveRecord::Migration[8.1]
  def change
    change_column_default :users, :notify_own_reservations, from: true, to: false
  end
end
