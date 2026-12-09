--liquibase formatted sql
--
-- Full baseline schema for agent-service, derived from the JPA entities
-- (com.project.agent.adapter.out.persistence.*). Column names/types match Hibernate's
-- default snake_case mapping so the app's ddl-auto=validate passes.
--
-- Safe on pre-existing databases: every object uses IF NOT EXISTS, so a changeSet is a
-- no-op where the object already exists and creates it on a fresh database. Liquibase
-- records each changeSet in DATABASECHANGELOG either way — no manual changelog-sync needed.

-- changeset agent-service:000-enable-pgvector
-- pgvector backs the conversation_embeddings RAG store. langchain4j's
-- PgVectorEmbeddingStore (createTable=true) also runs CREATE EXTENSION IF NOT EXISTS at
-- runtime, but creating an extension needs an rds_superuser-capable role; provisioning it
-- here (the migration runs as the RDS master user from SPRING_DATASOURCE_*) makes it a
-- declarative GitOps step and keeps the app from being the only thing that can create it.
-- Harmless if the extension already exists.
CREATE EXTENSION IF NOT EXISTS vector;

-- changeset agent-service:001-create-conversations
CREATE TABLE IF NOT EXISTS conversations (
    id         uuid          PRIMARY KEY,
    tenant_id  uuid          NOT NULL,
    user_id    uuid          NOT NULL,
    title      varchar(255),
    status     varchar(32)   NOT NULL,
    created_at timestamptz   NOT NULL,
    updated_at timestamptz   NOT NULL
);

-- changeset agent-service:002-create-messages
CREATE TABLE IF NOT EXISTS messages (
    id                uuid         PRIMARY KEY,
    content           text         NOT NULL,
    role              varchar(16)  NOT NULL,
    prompt_tokens     integer      NOT NULL,
    completion_tokens integer      NOT NULL,
    created_at        timestamptz  NOT NULL,
    conversation_id   uuid,
    position          integer,
    CONSTRAINT fk_messages_conversation
        FOREIGN KEY (conversation_id) REFERENCES conversations (id)
);

-- changeset agent-service:003-create-agent-executions
CREATE TABLE IF NOT EXISTS agent_executions (
    id                   uuid          PRIMARY KEY,
    version              bigint,
    conversation_id      uuid          NOT NULL,
    model_name           varchar(128)  NOT NULL,
    provider_name        varchar(64)   NOT NULL,
    status               varchar(16)   NOT NULL,
    prompt_tokens        integer       NOT NULL,
    completion_tokens    integer       NOT NULL,
    cost_amount          numeric(19,4) NOT NULL,
    cost_currency        varchar(3)    NOT NULL,
    latency_millis       bigint        NOT NULL,
    retrieval_confidence double precision,
    started_at           timestamptz   NOT NULL,
    completed_at         timestamptz
);

-- changeset agent-service:004-create-tool-executions
CREATE TABLE IF NOT EXISTS tool_executions (
    id                  uuid          PRIMARY KEY,
    tool_name           varchar(128)  NOT NULL,
    request             text          NOT NULL,
    response            text,
    status              varchar(16)   NOT NULL,
    latency_millis      bigint        NOT NULL,
    started_at          timestamptz   NOT NULL,
    completed_at        timestamptz,
    agent_execution_id  uuid,
    position            integer,
    CONSTRAINT fk_tool_executions_agent_execution
        FOREIGN KEY (agent_execution_id) REFERENCES agent_executions (id)
);

-- changeset agent-service:005-create-feedback
CREATE TABLE IF NOT EXISTS feedback (
    id              uuid         PRIMARY KEY,
    conversation_id uuid         NOT NULL,
    message_id      uuid         NOT NULL,
    rating          integer      NOT NULL,
    comment         text,
    created_at      timestamptz  NOT NULL,
    updated_at      timestamptz  NOT NULL
);

-- changeset agent-service:006-add-retrieval-confidence
-- Reconciles databases created before retrieval_confidence existed (no-op on fresh DBs,
-- where 003 already created the column). Persists RAG retrieval confidence per execution.
ALTER TABLE agent_executions
    ADD COLUMN IF NOT EXISTS retrieval_confidence double precision;

-- changeset agent-service:007-hybrid-search-fts-index runAlways:true splitStatements:false
-- splitStatements:false: this is a single PL/pgSQL DO block whose body contains semicolons
-- (and $$ dollar quoting); without it Liquibase splits on ';' and breaks the block
-- ("Unterminated dollar quote"). Send the whole block to Postgres as one statement.
-- Full-text GIN index backing hybrid RAG sparse retrieval. The conversation_embeddings
-- table is created by langchain4j at app runtime, so this is guarded on its existence and
-- runs on every sync until the table appears (then it is a cheap no-op via IF NOT EXISTS).
DO $$
BEGIN
    IF to_regclass('public.conversation_embeddings') IS NOT NULL THEN
        CREATE INDEX IF NOT EXISTS conversation_embeddings_text_fts_idx
            ON conversation_embeddings
            USING GIN (to_tsvector('english', text));
    END IF;
END $$;

-- changeset agent-service:008-create-conversation-event-store
-- Append-only event store: the write-side source of truth for the (now event-sourced)
-- Conversation aggregate. The conversations/messages tables above are a read-model projection
-- rebuilt from these events. (aggregate_id, sequence) is unique — that constraint is the
-- optimistic-concurrency guard on append. global_seq is a stream-wide order the outbox relay
-- walks to publish events to Kafka exactly once. Column types match the JPA entity
-- (com.project.agent.adapter.out.persistence.eventstore.ConversationEventEntity) so ddl-auto=validate passes.
CREATE TABLE IF NOT EXISTS conversation_event_store (
    global_seq   bigint       GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    event_id     uuid         NOT NULL,
    aggregate_id uuid         NOT NULL,
    tenant_id    uuid,
    sequence     bigint       NOT NULL,
    event_type   varchar(64)  NOT NULL,
    payload      jsonb        NOT NULL,
    occurred_at  timestamptz  NOT NULL,
    published    boolean      NOT NULL DEFAULT false,
    published_at timestamptz,
    CONSTRAINT uq_conversation_event_aggregate_sequence UNIQUE (aggregate_id, sequence),
    CONSTRAINT uq_conversation_event_event_id UNIQUE (event_id)
);

-- changeset agent-service:009-index-conversation-event-store-unpublished
-- Backs the relay's "next unpublished events in global order" query. Partial index keeps it
-- small: only rows still awaiting publication are indexed.
CREATE INDEX IF NOT EXISTS conversation_event_store_unpublished_idx
    ON conversation_event_store (global_seq)
    WHERE published = false;
--rollback DROP INDEX IF EXISTS conversation_event_store_unpublished_idx;

-- changeset agent-service:010-create-conversation-snapshot
-- One materialised aggregate state per conversation at a known version. Loading the snapshot
-- and replaying only later events bounds replay cost. Derived data: safe to truncate and rebuild
-- from conversation_event_store. Matches ConversationSnapshotEntity.
CREATE TABLE IF NOT EXISTS conversation_snapshot (
    aggregate_id uuid         NOT NULL PRIMARY KEY,
    version      bigint       NOT NULL,
    state        jsonb        NOT NULL,
    taken_at     timestamptz  NOT NULL
);

-- changeset agent-service:011-create-idempotency-keys
-- Request-idempotency store for unsafe, side-effecting operations (an agent run spends on the
-- LLM). A key is reserved IN_PROGRESS before the work starts and marked COMPLETED — pointing at
-- the resulting agent_executions row — once it succeeds, so a retry replays the recorded result
-- instead of re-running. expires_at bounds a stuck reservation: a crashed run's IN_PROGRESS row
-- becomes reclaimable after it, so a later retry is not blocked forever. Column names/types match
-- IdempotencyKeyEntity (com.project.agent.adapter.out.persistence.idempotency) so ddl-auto=validate passes.
CREATE TABLE IF NOT EXISTS idempotency_keys (
    idempotency_key varchar(200)  PRIMARY KEY,
    fingerprint     varchar(64)   NOT NULL,
    status          varchar(16)   NOT NULL,
    result_id       uuid,
    expires_at      timestamptz   NOT NULL,
    created_at      timestamptz   NOT NULL,
    updated_at      timestamptz   NOT NULL
);

-- changeset agent-service:012-index-idempotency-keys-expiry
-- Backs reclaiming expired IN_PROGRESS reservations (and a future TTL cleanup job).
CREATE INDEX IF NOT EXISTS idempotency_keys_expires_at_idx
    ON idempotency_keys (expires_at);
--rollback DROP INDEX IF EXISTS idempotency_keys_expires_at_idx;
