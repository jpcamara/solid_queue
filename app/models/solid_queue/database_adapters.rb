# frozen_string_literal: true

module SolidQueue
  # Enqueuing, claiming, finishing and releasing jobs, by database. Base runs
  # the models' code, given as a block; a database's adapter overrides what
  # it does differently.
  module DatabaseAdapters
    class << self
      def for(connection)
        if postgresql?(connection)
          @postgresql ||= Postgresql.new
        else
          @base ||= Base.new
        end
      end

      private
        # Active Record 7.1 lacks APIs the adapter's statements use. They're
        # tested on Active Record 8 and later.
        def postgresql?(connection)
          defined?(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter) &&
            connection.is_a?(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter) &&
            ActiveRecord.version >= Gem::Version.new("8.0")
        end
    end
  end
end
