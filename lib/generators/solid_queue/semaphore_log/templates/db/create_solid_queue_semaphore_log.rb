# For DatabaseAdapters::PostgresqlWithSemaphoreLog
class CreateSolidQueueSemaphoreLog < ActiveRecord::Migration[7.1]
  def change
    create_table :solid_queue_semaphore_log do |t|
      t.string :key, null: false
      t.bigint :semaphore_id, null: false # the id of the row that created the semaphore
      t.integer :value, null: false
      t.datetime :expires_at, null: false
      t.datetime :created_at, null: false

      # A key's newest row is the first one read going backwards
      t.index [ :key, :id ]
    end
  end
end
