require "test_helper"

class SolidQueue::DatabaseAdaptersTest < ActiveSupport::TestCase
  test "PostgreSQL gets its own adapter, other databases the base one" do
    expected = if SolidQueue::Record.connection.adapter_name == "PostgreSQL"
      SolidQueue::DatabaseAdapters::Postgresql
    else
      SolidQueue::DatabaseAdapters::Base
    end

    assert_instance_of expected, SolidQueue::Record.database_adapter
    assert_same SolidQueue::Record.database_adapter, SolidQueue::ReadyExecution.database_adapter
  end
end
