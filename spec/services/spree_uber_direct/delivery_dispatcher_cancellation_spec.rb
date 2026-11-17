# A canceled order must never be handed to an Uber Direct courier (S1 / N1).
#
# Dispatch runs in DeliveryDispatchJob after `order.completed` and retries for
# minutes; staff can cancel the order in between. The order's state is read
# from the database immediately before each external write, never from the
# copy the job loaded. All Uber HTTP is stubbed (WebMock); "the deliveries
# endpoint was not requested" is the assertion that no courier was booked.
RSpec.describe 'Uber Direct dispatch of a canceled order' do
  let(:store) { create(:store) }
  let(:stock_location) { create(:stock_location, name: 'Downtown Branch', phone: '+14155550100') }
  let!(:credential) { create(:uber_direct_credential, store: store) }
  let(:order) { create(:order, store: store, ship_address: create(:address, phone: '+14155550199')) }
  let!(:shipment) { create(:shipment, order: order, stock_location: stock_location) }

  let(:create_delivery) do
    stub_request(:post, "https://api.uber.com/v1/customers/#{credential.customer_id}/deliveries")
      .to_return(status: 200, body: { id: 'del_abc', status: 'pending', tracking_url: 'https://www.ubereats.com/orders/abc' }.to_json,
                 headers: { 'Content-Type' => 'application/json' })
  end

  before do
    stub_request(:post, 'https://auth.uber.com/oauth/v2/token')
      .to_return(status: 200, body: { access_token: 'test-token', expires_in: 3600 }.to_json,
                 headers: { 'Content-Type' => 'application/json' })
    order.update_columns(state: 'complete', completed_at: Time.current)
    create_delivery
  end

  def cancel_in_database! = Spree::Order.where(id: order.id).update_all(state: 'canceled')

  def stub_quote(&before_reply)
    stub_request(:post, "https://api.uber.com/v1/customers/#{credential.customer_id}/delivery_quotes").to_return do |_request|
      before_reply&.call
      { status: 200, body: { id: 'dqt_fresh', fee: 599, currency_type: 'USD', expires: 15.minutes.from_now.iso8601 }.to_json,
        headers: { 'Content-Type' => 'application/json' } }
    end
  end

  it 'dispatches an ordinary completed order (control)' do
    create(:uber_direct_quote_mapping, order: order, external_quote_id: 'dqt_1', quote_expires_at: 10.minutes.from_now)

    SpreeUberDirect::DeliveryDispatchJob.perform_now(order.id)

    expect(create_delivery).to have_been_requested.once
    expect(SpreeUberDirect::DeliveryMapping.find_by(order: order).external_delivery_id).to eq('del_abc')
  end

  it 'books no courier, requests no quote and records no delivery when the order was canceled before the job ran' do
    create(:uber_direct_quote_mapping, order: order, external_quote_id: 'dqt_1', quote_expires_at: 10.minutes.from_now)
    quote = stub_quote
    cancel_in_database!
    events = []
    subscription = ActiveSupport::Notifications.subscribe('delivery_dispatch_refused.spree_uber_direct') { |*, payload| events << payload }

    result = SpreeUberDirect::DeliveryDispatchJob.perform_now(order.id)

    expect(result).to be_nil
    expect(create_delivery).not_to have_been_requested
    expect(quote).not_to have_been_requested
    expect(SpreeUberDirect::DeliveryMapping.find_by(order: order)).to be_nil
    expect(events.map { |e| [e[:reason], e[:order_number]] }).to eq([[:order_canceled, order.number]])
  ensure
    ActiveSupport::Notifications.unsubscribe(subscription) if subscription
  end

  it 'reads the state from the database, not the stale copy loaded before the cancel' do
    create(:uber_direct_quote_mapping, order: order, external_quote_id: 'dqt_1', quote_expires_at: 10.minutes.from_now)
    stale = Spree::Order.find(order.id)
    cancel_in_database!

    SpreeUberDirect::DeliveryDispatcher.call(stale)

    expect(create_delivery).not_to have_been_requested
  end

  it 'books no courier when the cancel lands while a fresh quote is being requested' do
    quote = stub_quote { cancel_in_database! }

    SpreeUberDirect::DeliveryDispatcher.call(order)

    expect(quote).to have_been_requested
    expect(create_delivery).not_to have_been_requested
    expect(SpreeUberDirect::DeliveryMapping.find_by(order: order)).to be_nil
  end

  it 'books no courier on a retry after an earlier failed attempt, and leaves that failure on record' do
    create(:uber_direct_quote_mapping, order: order, external_quote_id: 'dqt_1', quote_expires_at: 10.minutes.from_now)
    failed = SpreeUberDirect::DeliveryMapping.create!(order: order, dispatch_error: 'timeout')
    cancel_in_database!

    SpreeUberDirect::DeliveryDispatchJob.perform_now(order.id)

    expect(create_delivery).not_to have_been_requested
    expect(failed.reload.dispatch_error).to eq('timeout')
    expect(failed.external_delivery_id).to be_nil
  end
end
