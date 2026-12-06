require "spec"
require "socket"
require "../../src/atomspace/distributed_storage"

private def voter_node(path : String? = nil) : AtomSpace::DistributedAtomSpaceCluster
  node = AtomSpace::DistributedAtomSpaceCluster.new(cluster_id: "voters", local_atomspace: AtomSpace::AtomSpace.new,
    host: "127.0.0.1", adaptive_heartbeat_enabled: false, state_path: path)
  node.vote_timeout = 500.milliseconds
  node.replication_timeout = 500.milliseconds
  node
end

private def settle(limit : Time::Span = 10.seconds, &) : Nil
  deadline = Time.monotonic + limit
  until yield
    break if Time.monotonic > deadline
    sleep 20.milliseconds
  end
end

private def started(node)
  node.start
  sleep 100.milliseconds
  node
end

private def join(node, seed) : Nil
  node.join_cluster(seed.local_node.host, seed.local_node.port).should be_true
end

private def ask_node(node, message) : JSON::Any
  socket = TCPSocket.new(node.local_node.host, node.local_node.port)
  begin
    socket.read_timeout = 5.seconds
    socket.puts(message.to_json)
    JSON.parse(socket.gets.not_nil!)
  ensure
    socket.close
  end
end

# Three members that know each other, the first leading.
private def trio : Array(AtomSpace::DistributedAtomSpaceCluster)
  nodes = Array.new(3) { started(voter_node) }
  join(nodes[1], nodes[0])
  join(nodes[2], nodes[0])
  settle { nodes.all? { |node| node.cluster_nodes.size == 3 } }
  nodes[0].start_election.should be_true
  nodes
end

private class Seen
  getter commands = [] of String

  def initialize(node)
    node.on_commit { |_, command| @commands << command.as_s }
    node.on_restore { |_, state| @commands = state.as_a.map(&.as_s) }
  end
end

describe "DistributedAtomSpaceCluster members that vote" do
  it "counts every member it knows until a change of members is made" do
    nodes = trio
    begin
      nodes.each { |node| node.voters.should be_nil }
      nodes[0].cluster_stats["voters"].raw.should be_nil
    ensure
      nodes.each(&.stop)
    end
  end

  it "puts a change of members in the log, and counts a majority by it" do
    nodes = trio
    leader, second, third = nodes
    begin
      index = leader.remove_member(third.node_id)
      index.should_not be_nil
      expected = [leader.node_id, second.node_id].sort
      leader.voters.not_nil!.sort.should eq(expected)
      settle { second.voters.try(&.sort) == expected && third.voters.try(&.sort) == expected }
      second.voters.not_nil!.sort.should eq(expected)
      # A member taken out still has the log.
      third.voters.not_nil!.sort.should eq(expected)
      leader.cluster_stats["voters"].as_a.map(&.as_s).sort.should eq(expected)

      # Two of two are needed now: the third leaving changes nothing ...
      third.stop
      leader.propose("with both").should_not be_nil
      # ... and the second leaving does not shrink the count either.
      second.stop
      leader.propose("alone").should be_nil
      leader.commit_index.should be < leader.log_size
    ensure
      nodes.each(&.stop)
    end
  end

  it "adds a member once it has caught up with the log" do
    leader = started(voter_node)
    late = started(voter_node)
    begin
      leader.start_election.should be_true
      leader_seen = Seen.new(leader)
      late_seen = Seen.new(late)
      leader.propose("before").should_not be_nil
      join(late, leader)
      settle { leader.cluster_nodes.size == 2 }

      index = leader.add_member(late.node_id)
      index.should_not be_nil
      expected = [leader.node_id, late.node_id].sort
      leader.voters.not_nil!.sort.should eq(expected)
      late.voters.not_nil!.sort.should eq(expected)
      late_seen.commands.should eq(["before"])

      leader.propose("after").should_not be_nil
      settle { late_seen.commands.size == 2 }
      late_seen.commands.should eq(["before", "after"])
      leader_seen.commands.should eq(["before", "after"])
      # Adding it again changes nothing.
      leader.add_member(late.node_id).should be_nil
    ensure
      leader.stop
      late.stop
    end
  end

  it "refuses what it cannot do, and passes a change from another member to the leader" do
    nodes = trio
    leader, second, third = nodes
    begin
      leader.add_member("nobody-known").should be_nil
      # Made on a follower, the change goes to the leader.
      second.remove_member(third.node_id).should_not be_nil
      leader.voters.not_nil!.sort.should eq([leader.node_id, second.node_id].sort)
      leader.remove_member(third.node_id).should be_nil # already out
      leader.remove_member(second.node_id).should_not be_nil
      leader.voters.should eq([leader.node_id])
      leader.remove_member(leader.node_id).should be_nil # the last one stays
    ensure
      nodes.each(&.stop)
    end
  end

  it "keeps a member that was taken out from standing or unseating the leader" do
    nodes = trio
    leader, second, third = nodes
    begin
      leader.remove_member(third.node_id).should_not be_nil
      settle { third.voters.try(&.size) == 2 }

      third.start_election.should be_false
      term = leader.term
      answer = ask_node(leader, {"type" => "vote_request", "term" => (term + 5).to_i64, "candidate_id" => third.node_id,
                                 "last_log_index" => 1000, "last_log_term" => (term + 5).to_i64})
      answer["granted"].as_bool.should be_false
      leader.term.should eq(term)
      leader.leader?.should be_true
    ensure
      nodes.each(&.stop)
    end
  end

  it "has a leader that was taken out step down once the change is committed" do
    nodes = trio
    leader, second, third = nodes
    begin
      leader.remove_member(leader.node_id).should_not be_nil
      leader.leader?.should be_false
      leader.voters.not_nil!.sort.should eq([second.node_id, third.node_id].sort)
      settle { second.voters.try(&.size) == 2 }
      second.start_election.should be_true
      second.leader?.should be_true
      second.propose("under the new leader").should_not be_nil
    ensure
      nodes.each(&.stop)
    end
  end

  it "takes a change back with the entries a new leader does not have" do
    node = started(voter_node)
    begin
      entry = ->(term : Int32, kind : String, data : JSON::Any) { {"term" => term, "kind" => kind, "data" => data} }
      config = JSON.parse(%([{"id": "x", "host": "127.0.0.1", "port": 1}, {"id": #{node.node_id.to_json}, "host": "127.0.0.1", "port": #{node.local_node.port}}]))
      ask_node(node, {"type" => "log_append", "term" => 1, "leader_id" => "x", "prev_index" => 0, "prev_term" => 0,
                      "entries" => [entry.call(1, "config", config)], "commit" => 0})["success"].as_bool.should be_true
      node.voters.not_nil!.sort.should eq(["x", node.node_id].sort)
      # A leader of a later term never had that entry.
      ask_node(node, {"type" => "log_append", "term" => 2, "leader_id" => "y", "prev_index" => 0, "prev_term" => 0,
                      "entries" => [entry.call(2, "command", JSON::Any.new("other"))], "commit" => 0})["success"].as_bool.should be_true
      node.voters.should be_nil
    ensure
      node.stop
    end
  end

  it "keeps who votes in a snapshot, across a restart and on a member brought up from it" do
    paths = Array.new(2) { File.tempname("cluster-voters", ".journal") }
    leader = started(voter_node(paths[0]))
    other = started(voter_node(paths[1]))
    late = voter_node
    begin
      leader.start_election.should be_true
      join(other, leader)
      settle { leader.cluster_nodes.size == 2 }
      leader.add_member(other.node_id).should_not be_nil
      leader_seen = Seen.new(leader)
      leader.propose("a").should_not be_nil
      expected = [leader.node_id, other.node_id].sort
      leader.compact(leader_seen.commands).should_not be_nil
      leader.log_terms.should be_empty
      leader.voters.not_nil!.sort.should eq(expected)

      # Restarted, the leader still counts by the change.
      leader.stop
      leader = started(voter_node(paths[0]))
      leader.voters.not_nil!.sort.should eq(expected)

      # A newcomer brought up from the snapshot learns who votes.
      leader.start_election.should be_true
      started(late)
      join(late, leader)
      settle { leader.cluster_nodes.size >= 2 && leader.cluster_nodes.any?(&.id.==(late.node_id)) }
      leader.replicate
      settle { late.voters.try(&.sort) == expected }
      late.voters.not_nil!.sort.should eq(expected)
      late.snapshot_index.should be >= 3
    ensure
      leader.stop
      other.stop
      late.stop
      paths.each do |path|
        File.delete(path) if File.exists?(path)
        File.delete("#{path}.tmp") if File.exists?("#{path}.tmp")
      end
    end
  end
end

describe "DistributedAtomSpaceCluster snapshots in chunks" do
  it "hands a large snapshot over in pieces" do
    leader = started(voter_node)
    late = voter_node
    begin
      leader.snapshot_chunk_size = 100
      leader.start_election.should be_true
      seen = Seen.new(leader)
      words = (1..40).map { |i| "command number #{i} with some words in it" }
      words.each { |word| leader.propose(word).should_not be_nil }
      leader.compact(seen.commands).should_not be_nil

      started(late)
      late_seen = Seen.new(late)
      join(late, leader)
      settle { leader.cluster_nodes.size == 2 }
      leader.replicate.should eq(1)
      late.snapshot_index.should eq(leader.snapshot_index)
      late_seen.commands.should eq(words)
    ensure
      leader.stop
      late.stop
    end
  end

  it "takes the pieces in order and says how much it holds" do
    node = started(voter_node)
    begin
      whole = {"data" => ["one", "two"], "atoms" => [] of String, "config" => nil}.to_json.to_slice
      piece = ->(from : Int32, size : Int32, done : Bool) {
        {"type" => "log_snapshot", "term" => 1, "leader_id" => "a-leader", "last_index" => 5, "last_term" => 1,
         "offset" => from, "chunk" => Base64.strict_encode(whole[from, size]), "done" => done}
      }
      # A piece from the middle before the first is turned down.
      answer = ask_node(node, piece.call(10, 10, false))
      answer["success"].as_bool.should be_false
      answer["offset"].as_i64.should eq(0)

      answer = ask_node(node, piece.call(0, 10, false))
      answer["success"].as_bool.should be_true
      answer["offset"].as_i64.should eq(10)
      # A piece that overlaps what is held is turned down too.
      answer = ask_node(node, piece.call(0 + 5, 10, false))
      answer["success"].as_bool.should be_false
      answer["offset"].as_i64.should eq(10)
      node.snapshot_index.should eq(0)

      answer = ask_node(node, piece.call(10, whole.size - 10, true))
      answer["success"].as_bool.should be_true
      node.snapshot_index.should eq(5)
      node.commit_index.should eq(5)
    ensure
      node.stop
    end
  end
end
