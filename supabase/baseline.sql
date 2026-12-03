-- Fresh-project baseline only. Do NOT apply to the existing hosted project.
-- Historical table definitions retained for data/ID compatibility; Java is not required.
BEGIN;
DO $$ BEGIN
  IF to_regclass('teamflow.users') IS NOT NULL THEN
    RAISE EXCEPTION 'TeamFlow already exists. Apply incremental migrations only.';
  END IF;
END $$;
-- Run once in your project's Supabase SQL Editor before starting TeamFlow.
-- This does not delete or move existing public/auth/storage data.

CREATE SCHEMA IF NOT EXISTS teamflow;
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA extensions;
DO $$
DECLARE api_role text;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace
        WHERE e.extname='pg_trgm' AND n.nspname IN ('extensions','teamflow')
    ) THEN
        RAISE EXCEPTION 'pg_trgm must be in extensions or teamflow. Review its current installation before relocating it; no automatic relocation is performed.';
    END IF;
    FOREACH api_role IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = api_role) THEN
            EXECUTE format('REVOKE ALL ON SCHEMA teamflow FROM %I', api_role);
            EXECUTE format('ALTER DEFAULT PRIVILEGES IN SCHEMA teamflow REVOKE ALL ON TABLES FROM %I', api_role);
            EXECUTE format('ALTER DEFAULT PRIVILEGES IN SCHEMA teamflow REVOKE ALL ON SEQUENCES FROM %I', api_role);
        END IF;
    END LOOP;
END $$;
REVOKE ALL ON SCHEMA teamflow FROM PUBLIC;
ALTER DEFAULT PRIVILEGES IN SCHEMA teamflow REVOKE ALL ON TABLES FROM PUBLIC;
ALTER DEFAULT PRIVILEGES IN SCHEMA teamflow REVOKE ALL ON SEQUENCES FROM PUBLIC;


SET LOCAL search_path = teamflow, extensions;
CREATE TABLE users (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    email varchar(254) NOT NULL UNIQUE CHECK (email = lower(email)),
    name varchar(100) NOT NULL,
    password_hash varchar(255) NOT NULL,
    enabled boolean NOT NULL DEFAULT true,
    email_verified boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE refresh_tokens (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES users(id),
    family_id uuid NOT NULL,
    token_hash varchar(64) NOT NULL UNIQUE,
    access_hash varchar(64) NOT NULL UNIQUE,
    access_expires_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    used boolean NOT NULL DEFAULT false,
    revoked boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX refresh_family_idx ON refresh_tokens(family_id);
CREATE INDEX refresh_user_idx ON refresh_tokens(user_id);
CREATE TABLE password_reset_tokens (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES users(id),
    token_hash varchar(64) NOT NULL UNIQUE,
    expires_at timestamptz NOT NULL,
    used boolean NOT NULL DEFAULT false
);
CREATE TABLE email_verification_tokens (LIKE password_reset_tokens INCLUDING ALL);
ALTER TABLE email_verification_tokens ADD FOREIGN KEY (user_id) REFERENCES users(id);
CREATE TABLE organizations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name varchar(100) NOT NULL,
    description varchar(2000) NOT NULL DEFAULT '',
    logo_url varchar(1000),
    created_by uuid NOT NULL REFERENCES users(id),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    archived_at timestamptz
);
CREATE TABLE organization_members (
    organization_id uuid NOT NULL REFERENCES organizations(id),
    user_id uuid NOT NULL REFERENCES users(id),
    role varchar(16) NOT NULL CHECK (role IN ('OWNER','ADMIN','MEMBER','VIEWER')),
    joined_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY(organization_id,user_id)
);
CREATE INDEX org_members_user_idx ON organization_members(user_id,organization_id);
CREATE TABLE organization_invitations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations(id),
    email varchar(254) NOT NULL,
    role varchar(16) NOT NULL CHECK(role IN ('ADMIN','MEMBER','VIEWER')),
    token_hash varchar(64) NOT NULL UNIQUE,
    invited_by uuid NOT NULL REFERENCES users(id),
    status varchar(16) NOT NULL DEFAULT 'PENDING' CHECK(status IN ('PENDING','ACCEPTED','REJECTED','REVOKED')),
    expires_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE(organization_id,id)
);
CREATE UNIQUE INDEX org_invitation_pending_idx ON organization_invitations(organization_id,email) WHERE status='PENDING';
CREATE TABLE audit_logs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid REFERENCES organizations(id),
    actor_id uuid NOT NULL REFERENCES users(id),
    action varchar(80) NOT NULL,
    resource_type varchar(40) NOT NULL,
    resource_id uuid,
    metadata jsonb NOT NULL DEFAULT '{}',
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX audit_tenant_date_idx ON audit_logs(organization_id,created_at DESC,id);

CREATE TABLE projects (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations(id),
    name varchar(150) NOT NULL,
    project_key varchar(10) NOT NULL CHECK(project_key ~ '^[A-Z][A-Z0-9]{1,9}$'),
    description varchar(4000) NOT NULL DEFAULT '',
    status varchar(16) NOT NULL CHECK(status IN ('PLANNED','ACTIVE','ON_HOLD','COMPLETED','ARCHIVED')),
    visibility varchar(16) NOT NULL CHECK(visibility IN ('ORGANIZATION','PRIVATE')),
    priority varchar(10) NOT NULL CHECK(priority IN ('LOW','MEDIUM','HIGH','URGENT')),
    start_date date,
    due_date date,
    created_by uuid NOT NULL REFERENCES users(id),
    next_task_number bigint NOT NULL DEFAULT 1 CHECK(next_task_number>0),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    archived_at timestamptz,
    UNIQUE(organization_id,id),
    UNIQUE(organization_id,project_key),
    CHECK(due_date IS NULL OR start_date IS NULL OR due_date>=start_date)
);
CREATE INDEX project_tenant_status_idx ON projects(organization_id,status,created_at DESC,id);
CREATE TABLE project_members (
    organization_id uuid NOT NULL,
    project_id uuid NOT NULL,
    user_id uuid NOT NULL,
    role varchar(20) NOT NULL CHECK(role IN ('PROJECT_MANAGER','CONTRIBUTOR','VIEWER')),
    PRIMARY KEY(organization_id,project_id,user_id),
    FOREIGN KEY(organization_id,project_id) REFERENCES projects(organization_id,id),
    FOREIGN KEY(organization_id,user_id) REFERENCES organization_members(organization_id,user_id) ON DELETE CASCADE
);
CREATE INDEX project_member_user_idx ON project_members(organization_id,user_id,project_id);
CREATE TABLE tasks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL,
    project_id uuid NOT NULL,
    task_number bigint NOT NULL CHECK(task_number>0),
    title varchar(200) NOT NULL,
    description varchar(10000) NOT NULL DEFAULT '',
    status varchar(16) NOT NULL CHECK(status IN ('TODO','IN_PROGRESS','IN_REVIEW','BLOCKED','DONE')),
    priority varchar(10) NOT NULL CHECK(priority IN ('LOW','MEDIUM','HIGH','URGENT')),
    reporter_id uuid NOT NULL REFERENCES users(id),
    assignee_id uuid,
    due_date date,
    estimated_effort numeric(8,2) CHECK(estimated_effort>=0),
    position integer NOT NULL DEFAULT 0 CHECK(position>=0),
    version bigint NOT NULL DEFAULT 0,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    completed_at timestamptz,
    deleted_at timestamptz,
    UNIQUE(organization_id,id),
    UNIQUE(organization_id,project_id,task_number),
    UNIQUE(organization_id,project_id,id),
    FOREIGN KEY(organization_id,project_id) REFERENCES projects(organization_id,id),
    FOREIGN KEY(organization_id,assignee_id) REFERENCES organization_members(organization_id,user_id) ON DELETE SET NULL (assignee_id),
    FOREIGN KEY(organization_id,project_id,assignee_id) REFERENCES project_members(organization_id,project_id,user_id) ON DELETE SET NULL (assignee_id)
);
CREATE INDEX task_board_idx ON tasks(organization_id,project_id,status,position,id) WHERE deleted_at IS NULL;
CREATE INDEX task_assignee_due_idx ON tasks(organization_id,assignee_id,due_date,id) WHERE deleted_at IS NULL;
CREATE INDEX task_updated_idx ON tasks(organization_id,updated_at DESC,id) WHERE deleted_at IS NULL;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE INDEX task_title_search_idx ON tasks USING gin(lower(title) gin_trgm_ops);
CREATE INDEX project_name_search_idx ON projects USING gin(lower(name) gin_trgm_ops);
CREATE TABLE task_comments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL,
    project_id uuid NOT NULL,
    task_id uuid NOT NULL,
    author_id uuid NOT NULL REFERENCES users(id),
    body varchar(5000) NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY(organization_id,project_id,task_id) REFERENCES tasks(organization_id,project_id,id),
    FOREIGN KEY(organization_id,project_id) REFERENCES projects(organization_id,id)
);
CREATE INDEX task_comments_page_idx ON task_comments(organization_id,task_id,created_at,id);
CREATE TABLE task_activity (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL,
    project_id uuid NOT NULL,
    task_id uuid,
    actor_id uuid NOT NULL REFERENCES users(id),
    action varchar(80) NOT NULL,
    detail varchar(300) NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY(organization_id,project_id) REFERENCES projects(organization_id,id),
    FOREIGN KEY(organization_id,project_id,task_id) REFERENCES tasks(organization_id,project_id,id)
);
CREATE INDEX task_activity_page_idx ON task_activity(organization_id,project_id,created_at DESC,id);
CREATE TABLE notifications (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL,
    project_id uuid,
    user_id uuid NOT NULL,
    message varchar(300) NOT NULL,
    read_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY(organization_id,user_id) REFERENCES organization_members(organization_id,user_id) ON DELETE CASCADE,
    FOREIGN KEY(organization_id,project_id) REFERENCES projects(organization_id,id)
);
CREATE INDEX notification_user_page_idx ON notifications(organization_id,user_id,created_at DESC,id);

-- Loaded only by the supabase profile. Do not move into the shared migration location.
DO $$
DECLARE api_role text;
BEGIN
    IF current_schema() <> 'teamflow' THEN
        RAISE EXCEPTION 'Supabase migrations must run in the private teamflow schema';
    END IF;
    FOREACH api_role IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = api_role) THEN
            EXECUTE format('REVOKE ALL ON SCHEMA teamflow FROM %I', api_role);
            EXECUTE format('REVOKE ALL ON ALL TABLES IN SCHEMA teamflow FROM %I', api_role);
            EXECUTE format('REVOKE ALL ON ALL SEQUENCES IN SCHEMA teamflow FROM %I', api_role);
            EXECUTE format('REVOKE ALL ON ALL FUNCTIONS IN SCHEMA teamflow FROM %I', api_role);
            EXECUTE format('ALTER DEFAULT PRIVILEGES IN SCHEMA teamflow REVOKE ALL ON TABLES FROM %I', api_role);
            EXECUTE format('ALTER DEFAULT PRIVILEGES IN SCHEMA teamflow REVOKE ALL ON SEQUENCES FROM %I', api_role);
        END IF;
    END LOOP;
END $$;
REVOKE ALL ON SCHEMA teamflow FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA teamflow FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA teamflow FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA teamflow FROM PUBLIC;
ALTER DEFAULT PRIVILEGES IN SCHEMA teamflow REVOKE ALL ON TABLES FROM PUBLIC;
ALTER DEFAULT PRIVILEGES IN SCHEMA teamflow REVOKE ALL ON SEQUENCES FROM PUBLIC;

-- Preserve application user IDs and all tenant foreign keys when adopting Supabase Auth.
ALTER TABLE users ADD COLUMN supabase_subject uuid UNIQUE;
ALTER TABLE users ALTER COLUMN password_hash DROP NOT NULL;
ALTER TABLE users ADD CONSTRAINT users_auth_identity_check
    CHECK (password_hash IS NOT NULL OR supabase_subject IS NOT NULL);

COMMIT;
