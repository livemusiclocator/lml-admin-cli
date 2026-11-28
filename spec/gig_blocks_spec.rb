# frozen_string_literal: true

require "stringio"
require "tempfile"

describe LmlAdmin::GigBlocks do
  before do
    @io = StringIO.new
    @err = StringIO.new
  end

  def run(*argv)
    output = LmlAdmin::Output.new(io: @io, err: @err)
    status = LmlAdmin::CLI.new(argv, output: output).run
    [status, @io.string]
  end

  def file(content)
    @file = Tempfile.new(["gigs", ".clipper"])
    @file.write(content)
    @file.close
    @file.path
  end

  # Answers each entry the way the API does: created, with the id it became.
  def stub_bulk_update(query: hash_including({}), result: "created")
    stub_request(:post, "https://api.example.test/v1/admin/gigs/bulk_update")
      .with(query: query)
      .to_return do |request|
        answered = LmlAdmin::BlockFile.split(request.body).each_with_index.map do |block, index|
          next block unless LmlAdmin::BlockFile.entry?(block)

          "#{block.chomp}\nresult: #{result}\n".sub(/\A(---\n)?/) { "#{Regexp.last_match(1)}id: g#{index}\n" }
        end
        { body: answered.join, headers: { "Content-Type" => "text/plain" } }
      end
  end

  it "sends the file as plain text with the venue and source in the query, and prints the answer" do
    request = stub_bulk_update(query: { "venue_id" => "v1", "source" => "research" })
    path = file("---\nname: Quiet Tuesday\ndate: 2026-09-02\n")

    status, printed = run("gigs", "bulk-update", "--file", path, "--venue-id", "v1", "--source", "research")

    expect(status).to eq(0)
    expect(printed).to eq("---\nid: g0\nname: Quiet Tuesday\ndate: 2026-09-02\nresult: created\n")
    expect(request.with(headers: { "Content-Type" => "text/plain; charset=utf-8" })).to have_been_requested
    expect(@err.string).to eq("created: 1\n")
  end

  it "says the source is the cli unless told otherwise, and leaves out a venue it was not given" do
    request = stub_bulk_update(query: { "source" => "cli" })

    run("gigs", "bulk-update", "--file", file("name: Quiet Tuesday\ndate: 2026-09-02\n"))

    expect(request).to have_been_requested
  end

  it "exits 1 when any entry failed" do
    stub_bulk_update(result: "invalid")

    status, = run("gigs", "bulk-update", "--file", file("name: Bad\ndate: someday\n"))

    expect(status).to eq(1)
  end

  it "sends a big file in batches of what the api will take" do
    stub_const("LmlAdmin::GigBlocks::BATCH_SIZE", 2)
    request = stub_bulk_update
    path = file((1..5).map { |n| "---\nname: Gig #{n}\ndate: 2026-09-0#{n}\n" }.join)

    _, printed = run("gigs", "bulk-update", "--file", path)

    expect(request).to have_been_requested.times(3)
    expect(printed.scan(/^name: (.*)$/).flatten).to eq((1..5).map { |n| "Gig #{n}" })
    expect(@err.string).to eq("created: 5\n")
  end

  it "reads standard input when the file is -" do
    request = stub_bulk_update

    original = $stdin
    $stdin = StringIO.new("name: Piped\ndate: 2026-09-01\n")
    run("gigs", "bulk-update", "--file", "-")
    $stdin = original

    expect(request.with(body: "name: Piped\ndate: 2026-09-01\n")).to have_been_requested
  end

  it "asks for a file" do
    status, printed = run("gigs", "bulk-update")

    expect(status).to eq(2)
    expect(printed).to include("Pass --file PATH")
  end

  it "sends nothing when the file holds no gigs" do
    request = stub_bulk_update

    status, printed = run("gigs", "bulk-update", "--file", file("\n"))

    expect(status).to eq(2)
    expect(printed).to include("There are no gigs")
    expect(request).not_to have_been_requested
  end

  it "reports a request the api refused outright" do
    stub_request(:post, %r{/v1/admin/gigs/bulk_update})
      .to_return(status: 422, body: '{"error":"There is no venue nope."}',
                 headers: { "Content-Type" => "application/json" })

    status, printed = run("gigs", "bulk-update", "--file", file("name: A\ndate: 2026-09-01\n"), "--venue-id", "nope")

    expect(status).to eq(1)
    expect(printed).to include("There is no venue nope.")
  end
end
