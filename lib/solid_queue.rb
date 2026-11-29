# frozen_string_literal: true

require "solid_queue/version"
require "solid_queue/engine"

require "active_job"
require "active_job/queue_adapters"
require "active_job/batch_id"

require "active_support"
require "active_support/core_ext/numeric/time"

require "zeitwerk"

loader = Zeitwerk::Loader.for_gem(warn_on_extra_files: false)
loader.ignore("#{__dir__}/solid_queue/tasks.rb")
loader.ignore("#{__dir__}/generators")
loader.ignore("#{__dir__}/puma")
# Only bin/jobs uses the CLI, and requires it. Eager loading it would load Thor in every process.
loader.do_not_eager_load("#{__dir__}/solid_queue/cli.rb")
loader.setup

module SolidQueue
  extend self

  DEFAULT_LOGGER = ActiveSupport::Logger.new($stdout)

  mattr_accessor :logger, default: DEFAULT_LOGGER
  mattr_accessor :app_executor, :on_thread_error, :connects_to

  mattr_accessor :use_skip_locked, default: true
  # Claim along a position per queue on PostgreSQL (DatabaseAdapters::Postgresql::ClaimCursors)
  mattr_accessor :claim_cursors, default: false
  mattr_accessor :claim_cursors_discovery_interval, default: 1.second
  mattr_accessor :claim_cursors_full_discovery_interval, default: 10.seconds

  mattr_accessor :process_heartbeat_interval, default: 60.seconds
  mattr_accessor :process_alive_threshold, default: 5.minutes
  mattr_accessor :fork_boot_timeout, default: 5.minutes

  mattr_accessor :shutdown_timeout, default: 5.seconds

  mattr_accessor :silence_polling, default: true

  mattr_accessor :supervisor_pidfile
  mattr_accessor :supervisor, default: false

  mattr_accessor :preserve_finished_jobs, default: true
  mattr_accessor :clear_finished_jobs_after, default: 1.day
  mattr_accessor :default_concurrency_control_period, default: 3.minutes

  # On PostgreSQL, the dispatcher seeks past the last scheduled job it
  # dispatched instead of reading due jobs from the start every time, and
  # reads them from the start every dispatch_cursors_full_pass_interval
  mattr_accessor :dispatch_cursors, default: false
  mattr_accessor :dispatch_cursors_full_pass_interval, default: 10.seconds

  # An adapter to run Solid Queue's operations instead of the one chosen for
  # the database, such as a subclass of DatabaseAdapters::Base
  mattr_accessor :database_adapter

  mattr_reader :time_zone

  def time_zone=(zone)
    @@time_zone = if zone
      resolved = zone.respond_to?(:tzinfo) ? zone : ActiveSupport::TimeZone[zone]
      resolved&.tzinfo&.name || zone.to_s
    end
  end

  delegate :on_start, :on_stop, :on_exit, to: Supervisor

  def schedule_recurring_task(key, **options)
    RecurringTask.create_dynamic_task(key, **options)
  end

  def unschedule_recurring_task(key)
    RecurringTask.delete_dynamic_task(key)
  end

  [ Dispatcher, Scheduler, Worker ].each do |process|
    define_singleton_method(:"on_#{process.name.demodulize.downcase}_start") do |&block|
      process.on_start(&block)
    end

    define_singleton_method(:"on_#{process.name.demodulize.downcase}_stop") do |&block|
      process.on_stop(&block)
    end

    define_singleton_method(:"on_#{process.name.demodulize.downcase}_exit") do |&block|
      process.on_exit(&block)
    end
  end

  def supervisor?
    supervisor
  end

  def silence_polling?
    silence_polling
  end

  def preserve_finished_jobs?
    preserve_finished_jobs
  end

  def deprecator
    @deprecator ||= ActiveSupport::Deprecation.new(next_major_version, "SolidQueue")
  end

  def instrument(channel, **options, &block)
    ActiveSupport::Notifications.instrument("#{channel}.solid_queue", **options, &block)
  end

  ActiveSupport.run_load_hooks(:solid_queue, self)
end
