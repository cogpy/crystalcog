# Distributed AtomSpace Clustering and Synchronization

This document describes the implementation of distributed AtomSpace clustering and synchronization in Crystal OpenCog, addressing the development roadmap requirement for "distributed AtomSpace clustering and synchronization."

## Overview

The distributed AtomSpace clustering system allows multiple OpenCog nodes to collaborate by sharing and synchronizing their knowledge bases. It provides:

- **Multi-node clustering**: Multiple AtomSpace instances can form a cluster
- **Automatic synchronization**: Changes are automatically propagated across nodes
- **Conflict resolution**: Handles concurrent modifications using various strategies
- **Data partitioning**: Distributes atoms across cluster nodes for load balancing
- **Replication**: Provides fault tolerance through data replication
- **Network communication**: TCP-based communication between cluster nodes

## Architecture

### Core Components

1. **DistributedAtomSpaceCluster**: Main coordination class that manages cluster membership, synchronization, and communication
2. **DistributedStorageNode**: Storage backend that integrates with clustering for data partitioning and replication
3. **ConflictResolver**: Handles resolution of concurrent modifications using different strategies
4. **ClusterMembershipManager**: Manages node discovery and cluster membership

### Key Features

#### Synchronization Strategies
- **LastWriteWins**: Simple conflict resolution - last modification wins
- **MergeUsingTruthValues**: Intelligent merging based on truth value confidence
- **VectorClock**: Uses vector clocks for causal ordering
- **ConsensusVoting**: Cluster-wide consensus for conflict resolution

#### Partitioning Strategies
- **RoundRobin**: Distributes atoms in round-robin fashion across nodes
- **HashBased**: Uses consistent hashing for deterministic partitioning
- **TypeBased**: Partitions based on atom types
- **LoadBalanced**: Dynamic partitioning based on node load

#### Replication Strategies
- **SingleCopy**: No replication (single copy per atom)
- **PrimaryBackup**: Primary node with backup replicas
- **FullReplication**: Replicate to all cluster nodes
- **QuorumBased**: Replicate to a quorum of nodes

## Usage Examples

### Basic Cluster Setup

```crystal
require "atomspace/atomspace_module"

# Create local AtomSpace
atomspace = AtomSpace.create_atomspace

# Create distributed cluster
cluster = AtomSpace.create_distributed_cluster(
  cluster_id: "my_cluster",
  atomspace: atomspace,
  host: "localhost",
  port: 25000
)

# Start the cluster
cluster.start

# Add atoms - they will be automatically synchronized
dog = cluster.add_atom(AtomSpace::ConceptNode.new("dog"))
animal = cluster.add_atom(AtomSpace::ConceptNode.new("animal"))
inheritance = cluster.add_atom(AtomSpace::InheritanceLink.new(dog, animal))

# Get cluster statistics
stats = cluster.cluster_stats
puts "Cluster has #{stats["total_nodes"]} nodes with #{stats["local_atomspace_size"]} atoms"

# Stop the cluster
cluster.stop
```

### Joining an Existing Cluster

```crystal
# Create a new node and join existing cluster
new_atomspace = AtomSpace.create_atomspace
new_cluster = AtomSpace.create_distributed_cluster("my_cluster", new_atomspace, port: 25001)

new_cluster.start

# Join the existing cluster by connecting to a seed node
success = new_cluster.join_cluster("localhost", 25000)
if success
  puts "Successfully joined cluster"
else
  puts "Failed to join cluster"
end
```

### Distributed Storage

```crystal
# Create distributed storage with specific strategies
storage = AtomSpace.create_distributed_storage(
  name: "my_storage",
  cluster: cluster,
  local_storage_backend: "sqlite",
  storage_path: "/data/distributed_storage",
  partition_strategy: AtomSpace::PartitionStrategy::HashBased,
  replication_strategy: AtomSpace::ReplicationStrategy::PrimaryBackup,
  replication_factor: 3
)

storage.open

# Store atoms - automatically partitioned and replicated
storage.store_atom(concept_node)
storage.store_atomspace(full_atomspace)

# Get distribution metrics
metrics = storage.distribution_metrics
puts "Load balance score: #{metrics["balance_score"]}"

# Manually trigger rebalancing
storage.rebalance_cluster
```

### Event Monitoring

```crystal
# Set up event observer for cluster monitoring
cluster.add_event_observer(->(event : AtomSpace::ClusterEvent, node_id : String) {
  case event
  when AtomSpace::ClusterEvent::NODE_JOINED
    puts "Node #{node_id} joined the cluster"
  when AtomSpace::ClusterEvent::NODE_LEFT
    puts "Node #{node_id} left the cluster"
  when AtomSpace::ClusterEvent::CONFLICT_DETECTED
    puts "Conflict detected in operation #{node_id}"
  when AtomSpace::ClusterEvent::SYNC_COMPLETED
    puts "Synchronization completed"
  end
})
```

### Electing a Leader

The members of a cluster can choose one of themselves as leader, by majority vote.

```crystal
node.start_election   # => true when this node now leads
node.leader?          # => true
node.term             # => 1
other.leader_id       # => node.node_id, once the announcement has arrived
other.leader          # => the leader's ClusterNodeInfo
```

- Votes are held in numbered terms. A node that stands opens a new term and asks every member it knows for its vote.
- A node votes once per term, for whoever asks first and has a log at least as far along as its own (see below). A candidate of an older term is refused and told the newer one.
- More than half of the known members, the candidate included, make a leader. It then tells the others, who follow it.
- Whoever sees a higher term than its own gives way: a leader that hears of one becomes a follower. Two leaders can never hold the same term.
- A member that left with `stop` is no longer counted. One that died without saying so is counted until the heartbeat drops it, so the rest can still elect while they are more than half.
- `ClusterEvent::LEADER_ELECTED` and `LEADER_LOST` reach the event observers with the leader's id. `cluster_stats` has `term`, `role` and `leader_id`.

To keep a leader in place without asking, set a timeout before `start`:

```crystal
node.election_timeout = 2.seconds
node.start
```

A leader then shows it is there three times per timeout. A node that hears from no leader for between one and two timeouts stands for election itself; the wait is drawn at random each time so that two nodes seldom stand at once. A leader that leaves or dies is replaced this way.

### Agreeing on a Sequence of Commands

Under a leader the members keep one log. Every member applies its entries in the same order.

```crystal
node.on_commit { |index, command| apply(command) }   # on every member

index = node.propose({"set" => "colour", "to" => "red"})   # from any member
index             # => the entry's number, or nil when it could not be committed
node.committed    # => the commands agreed on so far, in order
```

- `propose` takes anything that turns into JSON. The leader appends it to its log and hands it to the others. Any other member passes it to the leader it follows.
- An entry is committed once more than half of the known members hold it. `propose` returns its number then, after the members that answered have been told. It returns nil when there is no leader, no majority within `replication_timeout`, or a change of leader on the way; the command may still be committed later, so a caller that tries again has to cope with it being there twice.
- `on_commit` handlers run on each member for every committed command, in log order, once.
- Each message from the leader names the entry before the new ones. A member whose log does not have that entry says how far its own goes and is handed the rest from there: this is how a member that joined late or missed messages catches up. An entry left by a leader that did not prevail is replaced, with all after it. A committed entry is never replaced.
- A vote goes only to a candidate whose log ends in a later term than the voter's, or in the same term with no fewer entries. So a new leader holds everything that was committed.
- A new leader opens its term with an entry of its own. Entries are committed by counting only in the leader's own term, so this entry is what settles the ones earlier leaders left uncommitted. Entry numbers therefore count these too: the first command after the first election is entry 2.
- `replicate` hands every member what it lacks and the commit point, and returns how many are up to date. With `election_timeout` set the leader does this at each of its regular rounds.
- `cluster_stats` has `log_size`, `commit_index` and `last_applied`. `log_terms` lists the term of each entry.

Atoms can go through the log too:

```crystal
node.add_atom_in_order(link)   # => this node's atom once every reachable member has placed it
```

Every member places the atom at the same point in the same order, so all end with the same truth value and no conflict has to be resolved: an atom that is already there takes the truth value given, and its parts are used as they are. `add_atom` still spreads by broadcast, with conflicts resolved at each node.

### Coming Back After a Restart

A member given a state path is the same member when it comes back:

```crystal
node = AtomSpace::DistributedAtomSpaceCluster.new("cluster", atomspace,
  host: "10.0.0.5", state_path: "/var/lib/crystalcog/cluster.journal")
node.on_commit { |index, command| apply(command) }   # before start
node.start
node.join_cluster(seed_host, seed_port)
```

- The file keeps the member's id, its term, the vote it gave in that term, its log, and how far the log is committed. A change is on disk before the member answers for it, so a member cannot vote twice in one term by restarting, and an entry it said it held is still there.
- The file is a journal of JSON lines. It is written afresh in its shortest form each time it is read, and a last line torn by a crash is passed over.
- A committed entry stays committed, so the member applies what it knew to be committed at `start`, from the first entry after its snapshot, without waiting to hear from a leader. `on_commit` handlers see those commands again after a restart: register them before `start`, and let them rebuild what they build. The rest it learns from the leader as before.
- The committed index is noted without waiting for the disk. A note lost in a crash only means the member knows less to be committed when it comes back, and learns the rest from the leader. A note never counts for more entries than the log holds.
- The members it knows are not kept: the member joins again through a seed, under its old id. The leader then hands it only what it missed. Who votes, once changed through the log, is kept with the log (see below).
- Without a state path a member keeps all this in memory and is a new member each time.

### Cutting the Log Short

A log, and the file that keeps it, would grow without end. A member cuts its own short behind a snapshot of the application's state:

```crystal
node.on_restore { |index, state| rebuild(state) }   # before start
node.compact(current_state)                          # => the last entry it covers, or nil
```

- `compact` covers every entry the member has applied. `state` is anything that turns into JSON: the application's state with those commands applied, as `on_restore` will be given it. The atoms placed through the log (`add_atom_in_order`) go in the snapshot without being asked for.
- The entries it covers are dropped, from memory and from the state file, where the snapshot takes their place. Each member compacts when it likes.
- A leader sends its snapshot to a member that lacks entries the leader has dropped: one that joins late, or comes back after a long time away. The member takes it when it is newer than its own, keeps what it holds after it of the same term, places the snapshot's atoms and calls `on_restore`; the entries after the snapshot then reach `on_commit` as usual.
- The snapshot goes over in chunks of at most `snapshot_chunk_size` bytes (1 MiB unless set), one message each, so no message grows with the state. Each chunk says where in the whole it starts. The member takes them in order and answers a chunk out of place with how much it holds; the leader goes on from there. Nothing is taken until the last chunk is in.
- A member restarted from a kept snapshot calls `on_restore` at `start`, before anything after it.
- `log_size` is the number of the last entry, counting those a snapshot covers; `snapshot_index` the last one it covers. `log_terms` and `committed` are what follows the snapshot. `cluster_stats` has `snapshot_index`.

### Changing Who Votes

Joining through a seed makes a node known: it is handed the log and can be asked for its vote. Who counts towards a majority can instead be put in the log, one member at a time:

```crystal
leader.add_member(newcomer.node_id)   # => the change's entry number once committed, or nil
leader.remove_member(old.node_id)
node.voters                           # => the ids that vote, or nil before any change
```

- A change is a "config" entry naming the members that vote. Each member counts by the latest one it holds, committed or not, from the moment it has it; an entry taken back with the rest of a log that did not prevail takes the change back with it.
- Until the first change every member known counts, as before. The first change starts from the members the leader knows.
- From then on a member that leaves with `stop`, or that the heartbeat drops, still counts until a change takes it out. Two of three voting members can commit when the third has gone; one of two cannot.
- `add_member` takes a node the leader already knows. The leader first hands it the log, so that it does not hold up the next commit, and refuses one it cannot reach.
- One change at a time: a change while the last is not committed, or before the leader has committed an entry of its own term, returns nil. So does adding a member that votes, taking out one that does not, or taking out the last one. Made on any other member, the change goes to the leader.
- A member taken out stays known and is still handed the log. It does not stand, and the others turn down its vote requests without taking up its term, so a member that has not heard it was taken out cannot unseat the leader. A leader taken out leads until the change is committed, then steps down.
- Snapshots and the state file keep the latest change. A member brought up from a snapshot learns who votes from it. `cluster_stats` has `voters`.

This is Raft's election, log, snapshots and changes of members one at a time. What is not there: a joint change of several members at once.

## Configuration Options

### Cluster Configuration

- **cluster_id**: Unique identifier for the cluster
- **host/port**: Network binding for the cluster node
- **sync_strategy**: How to resolve conflicts (LastWriteWins, MergeUsingTruthValues, etc.)

### Storage Configuration

- **partition_strategy**: How to distribute data across nodes
- **replication_strategy**: How to replicate data for fault tolerance
- **replication_factor**: Number of copies to maintain
- **local_storage_backend**: Backend for local storage (file, sqlite, etc.)

### Network Configuration

- **heartbeat_interval**: How often to send heartbeat messages (default: 30 seconds)
- **stale_threshold**: When to consider a node as stale (default: 60 seconds)
- **sync_interval**: How often to process sync operations (default: 5 seconds)

## Performance Considerations

### Scalability
- The system is designed to handle clusters of 10-100 nodes efficiently
- Network bandwidth is the primary bottleneck for large-scale synchronization
- Hash-based partitioning provides good load distribution

### Optimization Strategies
- Use batch synchronization for bulk operations
- Implement compression for network messages
- Cache frequently accessed atoms locally
- Use load-balanced partitioning for dynamic workloads

### Monitoring Metrics
- **Balance Score**: Measure of load distribution (closer to 1.0 is better)
- **Sync Latency**: Time for changes to propagate across cluster
- **Network Utilization**: Bandwidth usage for cluster communication
- **Conflict Rate**: Frequency of conflicts requiring resolution

## Error Handling and Fault Tolerance

### Node Failures
- Automatic detection of failed nodes through heartbeat monitoring
- Redistribution of partitions when nodes leave the cluster
- Replica promotion to maintain data availability

### Network Partitions
- Graceful degradation when cluster is split
- Conflict resolution when partitions rejoin
- Vector clock tracking for causal consistency

### Data Consistency
- Vector clocks ensure causal ordering of operations
- Conflict resolution strategies handle concurrent modifications
- Quorum-based replication provides strong consistency when needed

## Integration with Existing Systems

### AtomSpace Integration
- Transparent integration with existing AtomSpace operations
- Automatic synchronization of local changes
- Event-driven architecture for minimal overhead

### Storage Backend Integration
- Works with existing storage backends (File, SQLite, Network)
- Pluggable architecture for custom storage implementations
- Seamless data migration between storage types

### Agent-Zero Integration
- Built on top of existing Agent-Zero distributed networking
- Reuses networking infrastructure and message handling
- Compatible with existing cognitive agent coordination

## Testing and Validation

### Unit Tests
- Comprehensive test suite covering all cluster operations
- Mock network infrastructure for isolated testing
- Property-based testing for conflict resolution strategies

### Integration Tests
- Multi-node cluster scenarios
- Network failure simulation
- Performance benchmarking

### Stress Testing
- Large-scale atom synchronization
- High-frequency modification workloads
- Network partition and recovery scenarios

## Future Enhancements

### Planned Improvements
- **Geographic Distribution**: Support for wide-area clustering
- **Advanced Partitioning**: ML-based partitioning strategies
- **Compression**: Network message compression for bandwidth efficiency
- **Security**: Authentication and encryption for cluster communication
- **Monitoring Dashboard**: Web-based cluster monitoring interface

### Research Directions
- **Consensus Algorithms**: Implementation of Raft or PBFT consensus
- **Stream Processing**: Real-time stream processing for live data
- **Federated Learning**: Privacy-preserving distributed learning
- **Blockchain Integration**: Immutable audit trail for knowledge updates

## API Reference

### Core Classes

#### DistributedAtomSpaceCluster
- `initialize(cluster_id, local_atomspace, host, port, sync_strategy)`
- `start()` / `stop()`: Cluster lifecycle management
- `join_cluster(seed_host, seed_port)`: Join existing cluster
- `add_atom(atom)` / `remove_atom(atom)`: Distributed atom operations
- `cluster_stats()`: Get cluster statistics
- `trigger_sync()` / `full_cluster_sync()`: Manual synchronization

#### DistributedStorageNode
- `initialize(name, cluster, backend, path, partition_strategy, replication_strategy)`
- `store_atom(atom)` / `fetch_atom(handle)`: Distributed storage operations
- `rebalance_cluster()`: Trigger cluster rebalancing
- `distribution_metrics()`: Get load distribution metrics

#### ConflictResolver
- `resolve(conflict, incoming_atom)`: Resolve conflicts using configured strategy

### Enums and Constants

#### SyncStrategy
- `LastWriteWins`, `MergeUsingTruthValues`, `VectorClock`, `ConsensusVoting`

#### PartitionStrategy  
- `RoundRobin`, `HashBased`, `TypeBased`, `LoadBalanced`

#### ReplicationStrategy
- `SingleCopy`, `PrimaryBackup`, `FullReplication`, `QuorumBased`

#### ClusterEvent
- `NODE_JOINED`, `NODE_LEFT`, `SYNC_STARTED`, `SYNC_COMPLETED`, `CONFLICT_DETECTED`, `CONFLICT_RESOLVED`

## Conclusion

The distributed AtomSpace clustering and synchronization system provides a robust foundation for building scalable, fault-tolerant OpenCog applications. It seamlessly integrates with the existing Crystal OpenCog architecture while adding powerful distributed capabilities.

The implementation addresses all key requirements from the development roadmap:
- ✅ Multi-node clustering with automatic discovery
- ✅ Real-time synchronization of knowledge bases  
- ✅ Conflict resolution for concurrent modifications
- ✅ Data partitioning and load balancing
- ✅ Fault tolerance through replication
- ✅ Performance monitoring and optimization tools

This foundation enables advanced use cases like distributed reasoning, collaborative learning, and large-scale knowledge processing across multiple machines or data centers.