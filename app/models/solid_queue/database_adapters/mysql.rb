# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Mysql < Base
      include Claiming, Finishing, CreatingExecutions
    end
  end
end
