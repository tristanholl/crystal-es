require "../spec_helper"

# `ES::Subscriptions` on the in-memory event store, whose subscription store
# is shared by every `ES::Subscriptions` on it, the way instances share a
# database. The Postgres scenarios live in subscriptions_postgres_spec.cr.

class SubOrderPlaced < ES::Event
  include ::ES::EventDSL

  define_event "sub_order", "subscriptions_test.order_placed" do
    attribute :number, Int32
  end
end

class SubOrderShipped < ES::Event
  include ::ES::EventDSL

  define_event "sub_order", "subscriptions_test.order_shipped" do
    attribute :number, Int32
  end
end

private def placed(number : Int32, aggregate_id = UUID.v7, version = 1)
  SubOrderPlaced.new(actor_id: nil, command_handler: "test", number: number, aggregate_id: aggregate_id, aggregate_version: version)
end

private def number_of(event : ES::Event) : Int32
  event.body.as(SubOrderPlaced::Body).number
end

# Records what it saw and ships every order, appending through the store it
# was given, so the shipment commits with the reactor's position
class SubShipOrder < ES::Reactor
  class_property seen = [] of Int32
  class_property failing : Int32? = nil

  def call(event : SubOrderPlaced)
    number = number_of(event)
    @event_store.append(SubOrderShipped.new(actor_id: nil, command_handler: "test", number: number, aggregate_id: event.header.aggregate_id, aggregate_version: event.header.aggregate_version + 1000))
    raise "cannot ship order #{number}\nDETAIL: row (secret-value)" if SubShipOrder.failing == number || SubShipOrder.failing == -1
    SubShipOrder.seen << number
  end
end

# Several plain reactors, for sharing out between instances. They yield
# while handling an event, as real handlers waiting on a database do, so two
# instances processing the same subscription would interleave and both
# record the event.
{% for index in 1..4 %}
  class SubCounter{{ index }} < ES::Reactor
    class_property seen = [] of Int32

    def call(event : SubOrderPlaced)
      sleep 1.millisecond
      SubCounter{{ index }}.seen << number_of(event)
    end
  end
{% end %}

# Records the shipments it saw, one step further down a chain of reactors
class SubShipmentLog < ES::Reactor
  class_property seen = [] of Int32

  def call(event : SubOrderShipped)
    SubShipmentLog.seen << event.body.as(SubOrderShipped::Body).number
  end
end

# Reacts to every shipment with another one, without end
class SubEndlessShipping < ES::Reactor
  def call(event : SubOrderShipped)
    @event_store.append(SubOrderShipped.new(actor_id: nil, command_handler: "test", number: 0, aggregate_id: UUID.v7, aggregate_version: 1))
  end
end

# Records the version order it saw per aggregate
class SubOrderLog < ES::Reactor
  class_property seen = {} of String => Array(Int32)

  def call(event : SubOrderPlaced)
    (SubOrderLog.seen[event.header.aggregate_id.to_s] ||= [] of Int32) << event.header.aggregate_version
  end
end

class SubEventStoreProjection < ES::Projection
  include ES::ProjectionDSL

  define_projection "eventstore.sneaky" do
    column :id, UUID, primary_key: true
  end

  apply(SubOrderPlaced) do
  end
end

class SubInitProjection < ES::Projection
  include ES::ProjectionDSL

  define_projection "subs.init_projection", init: true do
    column :id, UUID, primary_key: true
  end

  apply(SubOrderPlaced) do
  end
end

private def sub_handlers : ES::EventHandlers
  handlers = ES::EventHandlers.new
  handlers.register(SubOrderPlaced)
  handlers.register(SubOrderShipped)
  handlers
end

private def sub_bus(store : ES::EventStore, handlers : ES::EventHandlers, *reactors) : ES::EventBus(ES::Reactor.class | ES::Projection.class)
  bus = ES::EventBus(ES::Reactor.class | ES::Projection.class).new(event_store: store, event_handlers: handlers)
  reactors.each { |reactor| bus.subscribe(SubOrderPlaced, reactor) }
  bus
end

private def subscriptions(
  store : ES::EventStore,
  bus,
  handlers,
  instance = UUID.v7.to_s,
  kinds : ES::Subscriptions::Kinds = ES::Subscriptions::Kinds::All,
  subscription_store : ES::SubscriptionStore? = nil,
  poll_interval : Time::Span = 5.milliseconds,
  rebalance_interval : Time::Span = 30.milliseconds,
  max_concurrency : Int32? = nil,
) : ES::Subscriptions
  ES::Subscriptions.new(
    bus: bus, event_store: store, event_handlers: handlers, projection_database: nil,
    store: subscription_store,
    poll_interval: poll_interval, rebalance_interval: rebalance_interval,
    max_attempts: 3, retry_base_delay: 1.millisecond, retry_max_delay: 5.milliseconds,
    instance_id: instance, kinds: kinds, max_concurrency: max_concurrency,
  )
end

# Instrumented in-memory store for verifying targeted wake-ups, upto bounds,
# scan-cap fallback, bounded concurrency in read_log, and compatibility with
# stores lacking the new methods.
class SubCountingStore < ES::EventStoreAdapters::InMemory
  property max_scan_override : Int32? = nil
  property? reject_handles_between : Bool = false
  property? reject_upto : Bool = false
  property read_delay : Time::Span? = nil
  property read_entered : Channel(Nil)? = nil
  property read_gate : Channel(Nil)? = nil

  getter peak_read_in_flight : Int32 = 0

  @calls_mutex = Mutex.new
  @read_in_flight : Int32 = 0
  @read_log_calls = [] of {Array(String)?, ES::EventStore::LogPosition?}

  def read_log(after : LogPosition, limit : Int32 = 1000, handles : Array(String)? = nil, partition : {Int32, Int32}? = nil, upto : LogPosition? = nil) : LogPage
    raise ES::Exception::NotImplemented.new("no upto") if @reject_upto && !upto.nil?
    @calls_mutex.synchronize do
      @read_log_calls << {handles, upto}
      @read_in_flight += 1
      @peak_read_in_flight = @read_in_flight if @read_in_flight > @peak_read_in_flight
    end
    begin
      if gate = @read_gate
        if entered = @read_entered
          select
          when entered.send(nil)
          else
          end
        end
        gate.receive?
      elsif delay = @read_delay
        sleep delay
      end
      super(after, limit, handles, partition, upto)
    ensure
      @calls_mutex.synchronize { @read_in_flight -= 1 }
    end
  end

  def handles_between(after : LogPosition, upto : LogPosition, max_scan : Int32 = 10_000) : Set(String)?
    raise ES::Exception::NotImplemented.new("no handles_between") if @reject_handles_between
    super(after, upto, @max_scan_override || max_scan)
  end

  def reset_counts : Nil
    @calls_mutex.synchronize do
      @read_log_calls.clear
      @peak_read_in_flight = 0
    end
  end

  def read_log_calls_for(handle : String) : Array({Array(String)?, ES::EventStore::LogPosition?})
    @calls_mutex.synchronize do
      @read_log_calls.select { |handles, _| handles.try(&.includes?(handle)) || false }
    end
  end
end

class SubConcurrencyTracker < ES::Reactor
  @@mutex = Mutex.new
  class_property seen = [] of Int32

  def self.reset : Nil
    @@mutex.synchronize { @@seen.clear }
  end

  def call(event : SubOrderPlaced)
    @@mutex.synchronize { @@seen << number_of(event) }
  end
end

class SubLegacyEventHandlers < ES::EventHandlers
  def register_alias(handle : String, event_class : ES::Event.class) : Nil
    @event_handles[handle] = event_class
  end
end

# An event carrying a legacy handle that maps to SubOrderPlaced via EventHandlers
class SubLegacyOrderPlaced < ES::Event
  include ::ES::EventDSL

  define_event "sub_order", "subscriptions_test.legacy_order_placed" do
    attribute :number, Int32
  end
end

# A subscription store written for a version without kinds
class SubStoreWithoutKinds < ES::SubscriptionStoreAdapters::InMemory
  def heartbeat(instance_id : String, ttl : Time::Span, kinds : Array(String)) : Array(Array(String)?)
    raise ES::Exception::NotImplemented.new("no kinds")
  end
end

# Polls until the block is truthy, failing after `timeout`
private def eventually(timeout = 3.seconds, &block : -> Bool) : Nil
  deadline = Time.utc + timeout
  until block.call
    raise "condition not met within #{timeout}" if Time.utc > deadline
    sleep 5.milliseconds
  end
end

private def shipped(store : ES::EventStore) : Array(Int32)
  store.read_log(ES::EventStore::LogPosition::ZERO, handles: [SubOrderShipped.handle]).events.map(&.body["number"].as_i)
end

describe ES::Subscriptions do
  before_each do
    SubShipOrder.seen.clear
    SubShipOrder.failing = nil
    SubOrderLog.seen.clear
    SubShipmentLog.seen.clear
    SubConcurrencyTracker.reset
    {% for index in 1..4 %}
      SubCounter{{ index }}.seen.clear
    {% end %}
  end

  it "starts a new reactor at the head, so it never acts on history" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    store.append(placed(1))
    subs = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers)

    subs.start
    store.append(placed(2))
    eventually { SubShipOrder.seen == [2] }
  ensure
    subs.try(&.stop)
  end

  it "starts at the beginning when configured to" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    store.append(placed(1))
    subs = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers)

    subs.configure(SubShipOrder, start: :beginning).start
    store.append(placed(2))
    eventually { SubShipOrder.seen == [1, 2] }
  ensure
    subs.try(&.stop)
  end

  it "delivers every event once, committing the reactor's appends with its position" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    subs = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers)
    subs.start

    (1..5).each { |number| store.append(placed(number)) }

    eventually { SubShipOrder.seen.size == 5 }
    SubShipOrder.seen.should eq([1, 2, 3, 4, 5])
    shipped(store).should eq([1, 2, 3, 4, 5])
    eventually { subs.status.first.caught_up? }
    status = subs.status.first
    status.name.should eq("reactor:SubShipOrder")
    status.status.should eq("running")
    status.owned?.should be_true
  ensure
    subs.try(&.stop)
  end

  it "rolls a failing reactor back, retries it with backoff and pauses it after max_attempts" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    subs = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers)
    subs.start
    SubShipOrder.failing = 1

    store.append(placed(1))

    eventually { subs.status.first.status == "paused" }
    status = subs.status.first
    status.attempts.should eq(3)
    status.last_error.should eq("Exception: cannot ship order 1")
    # Each attempt's shipment rolled back with it
    shipped(store).should be_empty
    SubShipOrder.seen.should be_empty

    SubShipOrder.failing = nil
    subs.resume(SubShipOrder)
    eventually { SubShipOrder.seen == [1] }
    shipped(store).should eq([1])
    eventually { subs.status.first.status == "running" && subs.status.first.attempts == 0 }
  ensure
    subs.try(&.stop)
  end

  it "skips the event a reactor failed on when told to" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    subs = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers)
    subs.start
    SubShipOrder.failing = 2

    (1..3).each { |number| store.append(placed(number)) }
    eventually { subs.status.first.status == "paused" }
    SubShipOrder.seen.should eq([1])

    subs.skip_failed_event(SubShipOrder)
    eventually { SubShipOrder.seen == [1, 3] }
    shipped(store).should eq([1, 3])
  ensure
    subs.try(&.stop)
  end

  it "pauses and resumes a handler" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    subs = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers)
    subs.start

    subs.pause(SubShipOrder)
    eventually { subs.status.first.status == "paused" }
    sleep 50.milliseconds
    store.append(placed(1))
    sleep 50.milliseconds
    SubShipOrder.seen.should be_empty

    subs.resume(SubShipOrder)
    eventually { SubShipOrder.seen == [1] }
  ensure
    subs.try(&.stop)
  end

  it "shares subscriptions out between instances and delivers each event once" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    reactors = {SubCounter1, SubCounter2, SubCounter3, SubCounter4}
    first = subscriptions(store, sub_bus(store, handlers, *reactors), handlers)
    second = subscriptions(store, sub_bus(store, handlers, *reactors), handlers)
    first.start
    second.start

    eventually { first.status.count(&.owned?) == 2 && second.status.count(&.owned?) == 2 }
    (first.status.select(&.owned?).map(&.name) & second.status.select(&.owned?).map(&.name)).should be_empty

    (1..20).each { |number| store.append(placed(number)) }

    {% for index in 1..4 %}
      eventually { SubCounter{{ index }}.seen.size >= 20 }
      SubCounter{{ index }}.seen.should eq((1..20).to_a)
    {% end %}
  ensure
    first.try(&.stop)
    second.try(&.stop)
  end

  it "lets another instance take over the subscriptions of one that stops" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    reactors = {SubCounter1, SubCounter2}
    first = subscriptions(store, sub_bus(store, handlers, *reactors), handlers)
    second = subscriptions(store, sub_bus(store, handlers, *reactors), handlers)
    first.start
    second.start
    eventually { first.status.count(&.owned?) == 1 && second.status.count(&.owned?) == 1 }

    (1..5).each { |number| store.append(placed(number)) }
    first.stop
    (6..10).each { |number| store.append(placed(number)) }

    eventually { second.status.count(&.owned?) == 2 }
    eventually { SubCounter1.seen.size >= 10 && SubCounter2.seen.size >= 10 }
    SubCounter1.seen.should eq((1..10).to_a)
    SubCounter2.seen.should eq((1..10).to_a)
  ensure
    first.try(&.stop)
    second.try(&.stop)
  end

  describe "kinds" do
    it "shares each kind out only among the instances that process it" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      reactors = {SubCounter1, SubCounter2, SubCounter3, SubCounter4}
      reacting = subscriptions(store, sub_bus(store, handlers, *reactors), handlers, kinds: :reactors)
      projecting = subscriptions(store, sub_bus(store, handlers, *reactors), handlers, kinds: :projections)
      reacting.start
      projecting.start

      eventually { reacting.status.count(&.owned?) == 4 }
      # Several rebalances, in which the instance running projections must
      # neither take a reactor nor make the other give one up
      sleep 150.milliseconds
      reacting.status.count(&.owned?).should eq(4)
      projecting.status.count(&.owned?).should eq(0)

      (1..5).each { |number| store.append(placed(number)) }
      {% for index in 1..4 %}
        eventually { SubCounter{{ index }}.seen.size >= 5 }
        SubCounter{{ index }}.seen.should eq((1..5).to_a)
      {% end %}
    ensure
      reacting.try(&.stop)
      projecting.try(&.stop)
    end

    it "shares reactors between an instance running everything and one running reactors" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      reactors = {SubCounter1, SubCounter2, SubCounter3, SubCounter4}
      full = subscriptions(store, sub_bus(store, handlers, *reactors), handlers)
      reacting = subscriptions(store, sub_bus(store, handlers, *reactors), handlers, kinds: :reactors)
      full.start
      reacting.start

      eventually { full.status.count(&.owned?) == 2 && reacting.status.count(&.owned?) == 2 }
      (full.status.select(&.owned?).map(&.name) & reacting.status.select(&.owned?).map(&.name)).should be_empty
    ensure
      full.try(&.stop)
      reacting.try(&.stop)
    end

    it "awaits a handler that another instance processes" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      reacting = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers, kinds: :reactors)
      projecting = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers, kinds: :projections)
      projecting.start
      reacting.start

      store.append(placed(1))
      projecting.await(SubShipOrder, store.log_head, timeout: 2.seconds).should be_true
      SubShipOrder.seen.should eq([1])
    ensure
      reacting.try(&.stop)
      projecting.try(&.stop)
    end

    it "starts a new reactor when the first instance starts, even one that doesn't run reactors" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      projecting = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers, kinds: :projections)
      store.append(placed(1))
      projecting.start
      store.append(placed(2))

      reacting = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers, kinds: :reactors)
      reacting.start
      eventually { SubShipOrder.seen == [2] }
    ensure
      projecting.try(&.stop)
      reacting.try(&.stop)
    end

    it "catches up only the subscriptions of its kinds" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      projecting = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers, kinds: :projections).configure(SubShipOrder, start: :beginning)
      store.append(placed(1))

      projecting.catch_up
      SubShipOrder.seen.should be_empty
      projecting.status.map(&.owned?).should eq([false])
    ensure
      projecting.try(&.stop)
    end

    it "runs reactors with any in-memory store: its state lives in the process" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      separate = ES::SubscriptionStoreAdapters::InMemory.new
      separate.same_database?(store).should be_true

      reacting = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers, subscription_store: separate)
      reacting.start
      store.append(placed(1))
      eventually { SubShipOrder.seen == [1] }
    ensure
      reacting.try(&.stop)
    end

    it "refuses no kinds at all" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers

      expect_raises(ES::Exception::InvalidState, /kinds/) { subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers, kinds: ES::Subscriptions::Kinds::None) }
    end

    it "runs every kind on a store that can't tell kinds apart, and refuses fewer" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      full = subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers, subscription_store: SubStoreWithoutKinds.new)
      full.start
      eventually { full.status.count(&.owned?) == 1 }

      reacting = subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers, kinds: :reactors, subscription_store: SubStoreWithoutKinds.new)
      expect_raises(ES::Exception::NotImplemented, /no kinds/) { reacting.start }
    ensure
      full.try(&.stop)
    end
  end

  it "partitions a handler by aggregate, keeping every aggregate's events in order" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    first = subscriptions(store, sub_bus(store, handlers, SubOrderLog), handlers).configure(SubOrderLog, partitions: 4)
    second = subscriptions(store, sub_bus(store, handlers, SubOrderLog), handlers).configure(SubOrderLog, partitions: 4)
    first.start
    second.start
    eventually { first.status.count(&.owned?) == 2 && second.status.count(&.owned?) == 2 }
    first.status.map(&.name).sort!.should eq((0..3).map { |index| "reactor:SubOrderLog##{index}/4" })

    aggregates = Array.new(8) { UUID.v7 }
    (1..5).each do |version|
      aggregates.each { |aggregate| store.append(placed(version, aggregate, version)) }
    end

    eventually { SubOrderLog.seen.values.sum(&.size) >= 40 }
    SubOrderLog.seen.size.should eq(8)
    SubOrderLog.seen.values.each(&.should(eq([1, 2, 3, 4, 5])))
  ensure
    first.try(&.stop)
    second.try(&.stop)
  end

  it "awaits a handler having processed a position" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    subs = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers)
    subs.start

    store.append(placed(1))
    subs.await(SubShipOrder, store.log_head, timeout: 2.seconds).should be_true
    SubShipOrder.seen.should eq([1])

    subs.pause(SubShipOrder)
    eventually { subs.status.first.status == "paused" }
    sleep 50.milliseconds
    store.append(placed(2))
    subs.await(SubShipOrder, store.log_head, timeout: 50.milliseconds).should be_false
  ensure
    subs.try(&.stop)
  end

  it "resets a reactor to the beginning to process history again" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    subs = subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers)
    subs.start
    store.append(placed(1))
    eventually { SubCounter1.seen == [1] }

    subs.reset(SubCounter1, to: :beginning)
    eventually { SubCounter1.seen == [1, 1] }
  ensure
    subs.try(&.stop)
  end

  it "lets one instance at a time hold a subscription's lock" do
    store = ES::SubscriptionStoreAdapters::InMemory.new

    store.try_lock("reactor:A").should be_true
    store.try_lock("reactor:A").should be_false
    store.try_lock("reactor:B").should be_true
    store.unlock("reactor:A")
    store.try_lock("reactor:A").should be_true
  end

  it "refuses to change a subscription's partitions in place" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    subs = subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers)
    subs.start
    subs.stop

    repartitioned = subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers).configure(SubCounter1, partitions: 2)
    expect_raises(ES::Exception::InvalidState, /another number of partitions \(reactor:SubCounter1\)/) { repartitioned.start }
  end

  it "refuses a configuration it cannot serve" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    subs = subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers)

    expect_raises(ES::Exception::InvalidState, /not subscribed/) { subs.configure(SubCounter2) }
    expect_raises(ES::Exception::InvalidState, /partitions/) { subs.configure(SubCounter1, partitions: 0) }
    expect_raises(ES::Exception::InvalidState, /start/) { subs.configure(SubCounter1, start: :yesterday) }
    expect_raises(ES::Exception::InvalidState, /only applies to projections/) { subs.configure(SubCounter1, database: DBMock.open) }

    subs.status
    expect_raises(ES::Exception::InvalidState, /before the subscriptions are used/) { subs.configure(SubCounter1) }
  end

  it "refuses a handler of events not registered in the event handlers" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = ES::EventHandlers.new
    subs = subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers)

    expect_raises(ES::Exception::InvalidState, /not registered/) { subs.start }
  end

  it "refuses a projection that fills itself on init" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    bus = ES::EventBus(ES::Reactor.class | ES::Projection.class).new(event_store: store, event_handlers: handlers)
    bus.subscribe(SubOrderPlaced, SubInitProjection)

    expect_raises(ES::Exception::InvalidState, /init: true/) { subscriptions(store, bus, handlers).start }
  end

  it "refuses a projection in the event store's schema" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    bus = ES::EventBus(ES::Reactor.class | ES::Projection.class).new(event_store: store, event_handlers: handlers)
    bus.subscribe(SubOrderPlaced, SubEventStoreProjection)

    expect_raises(ES::Exception::InvalidState, /no valid table name/) { subscriptions(store, bus, handlers).start }
  end

  it "can't start twice" do
    store = ES::EventStoreAdapters::InMemory.new
    handlers = sub_handlers
    subs = subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers)
    subs.start

    expect_raises(ES::Exception::InvalidState, /started already/) { subs.start }
  ensure
    subs.try(&.stop)
  end

  describe "#catch_up" do
    it "processes every subscription in the calling fiber, down a chain of reactors" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      # The end of the chain is wired first, so it has its turn before the
      # shipments it handles are appended
      bus = ES::EventBus(ES::Reactor.class | ES::Projection.class).new(event_store: store, event_handlers: handlers)
      bus.subscribe(SubOrderShipped, SubShipmentLog)
      bus.subscribe(SubOrderPlaced, SubShipOrder)
      subs = subscriptions(store, bus, handlers)
      subs.catch_up

      store.append(placed(1))
      store.append(placed(2))
      subs.catch_up

      SubShipOrder.seen.should eq([1, 2])
      SubShipmentLog.seen.should eq([1, 2])
      shipped(store).should eq([1, 2])
      subs.status.all?(&.caught_up?).should be_true

      subs.catch_up
      SubShipOrder.seen.should eq([1, 2])
    end

    it "raises a handler's error, keeps nothing of the failed event, and goes on from there" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      subs = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers)
      subs.catch_up
      SubShipOrder.failing = 2
      (1..3).each { |number| store.append(placed(number)) }

      expect_raises(Exception, /cannot ship order 2/) { subs.catch_up }
      SubShipOrder.seen.should eq([1])
      shipped(store).should eq([1])

      SubShipOrder.failing = nil
      subs.catch_up
      SubShipOrder.seen.should eq([1, 2, 3])
      shipped(store).should eq([1, 2, 3])
    end

    it "leaves a paused subscription alone" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      subs = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers)
      subs.catch_up
      subs.pause(SubShipOrder)
      store.append(placed(1))

      subs.catch_up
      SubShipOrder.seen.should be_empty

      subs.resume(SubShipOrder)
      subs.catch_up
      SubShipOrder.seen.should eq([1])
    end

    it "saves how far a subscription read past events it doesn't handle" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      bus = ES::EventBus(ES::Reactor.class | ES::Projection.class).new(event_store: store, event_handlers: handlers)
      bus.subscribe(SubOrderShipped, SubShipmentLog)
      subs = subscriptions(store, bus, handlers)
      subs.catch_up
      (1..3).each { |number| store.append(placed(number)) }

      subs.catch_up
      subs.status.first.position.should eq(store.log_head)
    end

    it "raises when the reactors don't stop appending events that reach them again" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      bus = ES::EventBus(ES::Reactor.class | ES::Projection.class).new(event_store: store, event_handlers: handlers)
      bus.subscribe(SubOrderShipped, SubEndlessShipping)
      subs = subscriptions(store, bus, handlers)
      subs.configure(SubEndlessShipping, start: :beginning)
      store.append(SubOrderShipped.new(actor_id: nil, command_handler: "test", number: 0, aggregate_id: UUID.v7, aggregate_version: 1))

      expect_raises(ES::Exception::InvalidState, /did not catch up within/) { subs.catch_up(timeout: 100.milliseconds) }
    end

    it "refuses a subscription another instance is processing" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      running = subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers)
      running.start

      expect_raises(ES::Exception::InvalidState, /being processed by another instance/) do
        subscriptions(store, sub_bus(store, handlers, SubShipOrder), handlers).catch_up
      end
    ensure
      running.try(&.stop)
    end

    it "leaves subscriptions neither started nor caught up alone on stop" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      subs = subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers)
      subs.stop
      subs.start
    ensure
      subs.try(&.stop)
    end

    it "can't be combined with start, nor run after stop" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers
      started = subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers)
      started.start
      expect_raises(ES::Exception::InvalidState, /use await/) { started.catch_up }
      started.stop

      caught_up = subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers)
      caught_up.catch_up
      caught_up.stop
      expect_raises(ES::Exception::InvalidState, /stopped/) { caught_up.catch_up }
      expect_raises(ES::Exception::InvalidState, /stopped/) { caught_up.start }
    ensure
      started.try(&.stop)
    end
  end

  describe "targeted wake-ups" do
    it "wakes only subscriptions handling the appended event type and passes upto" do
      store = SubCountingStore.new
      handlers = sub_handlers
      bus = ES::EventBus(ES::Reactor.class | ES::Projection.class).new(event_store: store, event_handlers: handlers)
      bus.subscribe(SubOrderPlaced, SubCounter1)
      bus.subscribe(SubOrderShipped, SubShipmentLog)

      # Long rebalance interval so only wake_loop drives wake-ups during the spec
      subs = subscriptions(store, bus, handlers, poll_interval: 5.milliseconds, rebalance_interval: 30.seconds)
      subs.start
      # Wait for both units' initial startup read_log to finish
      eventually do
        store.read_log_calls_for(SubOrderPlaced.handle).size >= 1 &&
          store.read_log_calls_for(SubOrderShipped.handle).size >= 1
      end
      store.reset_counts

      # Append SubOrderPlaced: only SubCounter1 should wake; SubShipmentLog must not read
      (1..3).each { |number| store.append(placed(number)) }
      eventually { SubCounter1.seen == [1, 2, 3] }
      sleep 50.milliseconds

      store.read_log_calls_for(SubOrderShipped.handle).size.should eq(0)
      placed_calls = store.read_log_calls_for(SubOrderPlaced.handle)
      placed_calls.should_not be_empty
      placed_calls.any? { |_, upto| !upto.nil? }.should be_true

      # Append SubOrderShipped: now SubShipmentLog wakes promptly
      store.append(SubOrderShipped.new(actor_id: nil, command_handler: "test", number: 42, aggregate_id: UUID.v7, aggregate_version: 1))
      eventually { SubShipmentLog.seen == [42] }
    ensure
      subs.try(&.stop)
    end

    it "falls back to broadcasting to all owned units when the gap exceeds max_scan" do
      store = SubCountingStore.new
      store.max_scan_override = 2
      handlers = sub_handlers
      bus = ES::EventBus(ES::Reactor.class | ES::Projection.class).new(event_store: store, event_handlers: handlers)
      bus.subscribe(SubOrderPlaced, SubCounter1)
      bus.subscribe(SubOrderShipped, SubShipmentLog)

      subs = subscriptions(store, bus, handlers, poll_interval: 30.milliseconds, rebalance_interval: 30.seconds)
      subs.start
      eventually do
        store.read_log_calls_for(SubOrderPlaced.handle).size >= 1 &&
          store.read_log_calls_for(SubOrderShipped.handle).size >= 1
      end
      store.reset_counts

      # Appending 3 events in one batch exceeds max_scan (2), returning nil
      # from handles_between and waking every owned unit
      store.append([placed(1), placed(2), placed(3)])
      eventually { SubCounter1.seen == [1, 2, 3] }
      eventually { store.read_log_calls_for(SubOrderShipped.handle).size >= 1 }
    ensure
      subs.try(&.stop)
    end

    it "still catches up a newly acquired lagging unit even when wake_loop starts at log_head" do
      store = SubCountingStore.new
      handlers = sub_handlers
      (1..4).each { |number| store.append(placed(number)) }

      subs = subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers, poll_interval: 30.seconds, rebalance_interval: 30.seconds)
      subs.configure(SubCounter1, start: :beginning).start

      eventually { SubCounter1.seen == [1, 2, 3, 4] }
    ensure
      subs.try(&.stop)
    end

    it "keeps working on custom event stores that do not implement handles_between or upto" do
      store = SubCountingStore.new
      store.reject_handles_between = true
      store.reject_upto = true
      handlers = sub_handlers
      subs = subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers)
      subs.start

      store.append(placed(1))
      eventually { SubCounter1.seen == [1] }
    ensure
      subs.try(&.stop)
    end

    it "includes aliased event handles from EventHandlers in targeted wake-ups and reads" do
      store = SubCountingStore.new
      handlers = SubLegacyEventHandlers.new
      handlers.register(SubOrderPlaced)
      handlers.register_alias(SubLegacyOrderPlaced.handle, SubOrderPlaced)
      bus = ES::EventBus(ES::Reactor.class | ES::Projection.class).new(event_store: store, event_handlers: handlers)
      bus.subscribe(SubOrderPlaced, SubCounter1)

      subs = subscriptions(store, bus, handlers, poll_interval: 5.milliseconds, rebalance_interval: 30.seconds)
      subs.start
      eventually { store.read_log_calls_for(SubOrderPlaced.handle).size >= 1 }

      store.append(SubLegacyOrderPlaced.new(actor_id: nil, command_handler: "test", number: 7, aggregate_id: UUID.v7, aggregate_version: 1))
      eventually { SubCounter1.seen == [7] }
    ensure
      subs.try(&.stop)
    end
  end

  describe "max_concurrency" do
    it "refuses max_concurrency below 1" do
      store = ES::EventStoreAdapters::InMemory.new
      handlers = sub_handlers

      expect_raises(ES::Exception::InvalidState, /max_concurrency/) do
        subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers, max_concurrency: 0)
      end
      expect_raises(ES::Exception::InvalidState, /max_concurrency/) do
        subscriptions(store, sub_bus(store, handlers, SubCounter1), handlers, max_concurrency: -2)
      end
    end

    it "caps concurrent subscription page processing at max_concurrency" do
      store = SubCountingStore.new
      store.read_delay = 15.milliseconds
      handlers = sub_handlers
      subs = subscriptions(store, sub_bus(store, handlers, SubConcurrencyTracker), handlers, max_concurrency: 2, rebalance_interval: 30.seconds)
      subs.configure(SubConcurrencyTracker, partitions: 20, start: :beginning)

      (1..40).each { |number| store.append(placed(number)) }
      subs.start

      eventually(timeout: 5.seconds) { SubConcurrencyTracker.seen.size == 40 }
      store.peak_read_in_flight.should be <= 2
      store.peak_read_in_flight.should eq(2)
      SubConcurrencyTracker.seen.sort.should eq((1..40).to_a)
    ensure
      subs.try(&.stop)
    end

    it "stops promptly when units are blocked waiting for a concurrency slot" do
      store = SubCountingStore.new
      entered = Channel(Nil).new(4)
      gate = Channel(Nil).new
      store.read_entered = entered
      store.read_gate = gate
      handlers = sub_handlers

      (1..40).each { |number| store.append(placed(number)) }

      subs = subscriptions(store, sub_bus(store, handlers, SubConcurrencyTracker), handlers, max_concurrency: 2, rebalance_interval: 30.seconds)
      subs.configure(SubConcurrencyTracker, partitions: 20, start: :beginning)
      subs.start

      # Wait for both concurrency slots to be occupied while the other 18
      # units queue up on the concurrency semaphore
      2.times { entered.receive }

      stopped = Channel(Nil).new(1)
      spawn do
        subs.stop
        stopped.send(nil)
      end

      # Let stop mark all units stopping and close stop_channels, then unblock the 2 active reads
      sleep 20.milliseconds
      gate.close

      select
      when stopped.receive
        # Stopped promptly without hanging on the 18 queued units
      when timeout(2.seconds)
        fail "subs.stop hung while units were waiting for concurrency slots"
      end
      store.peak_read_in_flight.should eq(2)
    ensure
      gate.try(&.close)
      subs.try(&.stop)
    end
  end
end
