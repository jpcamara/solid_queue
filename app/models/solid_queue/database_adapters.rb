# frozen_string_literal: true

module SolidQueue
  # Claiming and finishing jobs, by database. Base runs the models' code, given
  # as a block; a database's adapter overrides what it does differently.
  module DatabaseAdapters
    class << self
      def for(connection)
        if postgresql?(connection)
          @postgresql ||= Postgresql.new
        elsif mysql?(connection)
          @mysql ||= Mysql.new
        else
          @base ||= Base.new
        end
      end

      private
        def postgresql?(connection)
          defined?(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter) &&
            connection.is_a?(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter)
        end

        def mysql?(connection)
          defined?(ActiveRecord::ConnectionAdapters::AbstractMysqlAdapter) &&
            connection.is_a?(ActiveRecord::ConnectionAdapters::AbstractMysqlAdapter) && !connection.mariadb?
        end
    end
  end
end
