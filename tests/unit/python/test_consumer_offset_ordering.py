"""Offset commits must never cover an event that is only in memory."""

import json

from kafka.structs import TopicPartition


class _Record:
    def __init__(self, value, offset, topic="ash-logs", partition=0):
        self.value = value
        self.topic = topic
        self.partition = partition
        self.offset = offset


class _RecordingConsumer:
    """Records, at every commit, which offsets were still only in memory."""

    def __init__(self, owner, records):
        self._owner = owner
        self._records = iter(records)
        self.unsafe_commits = []
        self.commits = []
        self.closed = False

    def __iter__(self):
        return self

    def __next__(self):
        return next(self._records)

    def metrics(self):
        return {}

    def assignment(self):
        return {TopicPartition("ash-logs", 0)}

    def commit(self, offsets=None):
        assert offsets is not None, "commit() without explicit offsets"
        committed = {tp.partition: meta.offset for tp, meta in offsets.items()}
        self.commits.append(committed)
        for info in self._owner.batch_offsets:
            if info is None:
                continue
            _topic, partition, next_offset = info
            # next_offset - 1 is the record's own offset; committing a value
            # greater than that acknowledges the record.
            if committed.get(partition, 0) > next_offset - 1:
                self.unsafe_commits.append((committed, next_offset - 1))

    def close(self):
        self.closed = True


def test_dead_lettered_record_does_not_commit_past_buffered_events(
    consumer_factory, event_factory
):
    consumer = consumer_factory(batch_size=100)
    valid = json.dumps(event_factory()).encode()
    fake = _RecordingConsumer(
        consumer, [_Record(valid, offset=0), _Record(b"{not json", offset=1)]
    )
    consumer.consumer = fake

    consumer.run()

    assert fake.unsafe_commits == [], (
        "offset committed while an earlier event was only in batch_buffer: "
        f"{fake.unsafe_commits}"
    )


def test_invalid_event_tail_advances_offset(consumer_factory, event_factory):
    consumer = consumer_factory(batch_size=100)
    invalid = event_factory()
    del invalid["timestamp"]
    fake = _RecordingConsumer(
        consumer, [_Record(json.dumps(invalid).encode(), offset=3)]
    )
    consumer.consumer = fake

    consumer.run()

    assert fake.commits and fake.commits[-1] == {0: 4}, fake.commits


def test_failed_flush_keeps_deferred_dead_letter_offset(
    consumer_factory, event_factory
):
    consumer = consumer_factory(batch_size=100)
    consumer.batch_buffer = [event_factory()]
    consumer.batch_raw_texts = [None]
    consumer.batch_offsets = [("ash-logs", 0, 1)]
    consumer._record_dead_lettered_offset(("ash-logs", 0, 2))
    assert consumer._pending_commits == {}

    def _fail(_events):
        raise OSError("disk full")

    consumer._write_file_batch = _fail
    consumer._flush_batch()

    assert consumer._pending_commits == {}
    assert consumer.batch_deferred_offsets == [("ash-logs", 0, 2)]

    del consumer._write_file_batch
    consumer._flush_batch()

    assert consumer._pending_commits == {("ash-logs", 0): 2}
    assert consumer.batch_deferred_offsets == []
