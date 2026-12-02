-- Additive migration over the existing teamflow/Flyway schema. Never recreate user data.
-- Only the authenticated dispatcher is exposed. Table access stays private.
CREATE SCHEMA IF NOT EXISTS teamflow_rpc;
REVOKE ALL ON SCHEMA teamflow_rpc FROM PUBLIC, anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA teamflow_rpc REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

CREATE FUNCTION teamflow_rpc.fail(code integer, message text) RETURNS void
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN RAISE EXCEPTION USING ERRCODE = 'PT' || code::text, MESSAGE = message; END $$;

CREATE FUNCTION teamflow_rpc.camel(value jsonb) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $$
DECLARE result jsonb; k text; v jsonb; parts text[]; key text; n integer;
BEGIN
  IF jsonb_typeof(value) = 'array' THEN
    SELECT coalesce(jsonb_agg(teamflow_rpc.camel(x)), '[]') INTO result FROM jsonb_array_elements(value) x;
    RETURN result;
  ELSIF jsonb_typeof(value) = 'object' THEN
    result := '{}';
    FOR k,v IN SELECT * FROM jsonb_each(value) LOOP
      parts := string_to_array(k,'_'); key := parts[1];
      FOR n IN 2..coalesce(array_length(parts,1),1) LOOP
        key := key || upper(left(parts[n],1)) || substr(parts[n],2);
      END LOOP;
      result := result || jsonb_build_object(key,teamflow_rpc.camel(v));
    END LOOP;
    RETURN result;
  END IF;
  RETURN value;
END $$;

CREATE FUNCTION teamflow_rpc.reply(body jsonb DEFAULT NULL, status integer DEFAULT 200) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
 SELECT jsonb_build_object('status',status,'body',teamflow_rpc.camel(body))
$$;

CREATE FUNCTION teamflow_rpc.required(body jsonb, key text, maximum integer, minimum integer DEFAULT 1)
RETURNS text LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE value text := body->>key;
BEGIN
 IF jsonb_typeof(body->key) IS DISTINCT FROM 'string' OR length(value)>maximum
    OR length(value)<minimum OR (minimum>0 AND btrim(value)='') THEN
   PERFORM teamflow_rpc.fail(400,'Invalid ' || key);
 END IF;
 RETURN value;
END $$;

CREATE FUNCTION teamflow_rpc.choice(value text, choices text[]) RETURNS text
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
 IF value IS NULL OR NOT value = ANY(choices) THEN PERFORM teamflow_rpc.fail(400,'Invalid selection'); END IF;
 RETURN value;
END $$;

CREATE FUNCTION teamflow_rpc.audit(actor uuid, org uuid, action text, kind text, resource uuid)
RETURNS void LANGUAGE sql SET search_path = '' AS $$
 INSERT INTO teamflow.audit_logs(actor_id,organization_id,action,resource_type,resource_id)
 VALUES(actor,org,action,kind,resource)
$$;

CREATE FUNCTION teamflow_rpc.activity(actor uuid, org uuid, project uuid, task uuid, action text, detail text)
RETURNS void LANGUAGE sql SET search_path = '' AS $$
 INSERT INTO teamflow.task_activity(actor_id,organization_id,project_id,task_id,action,detail)
 VALUES(actor,org,project,task,action,left(detail,300))
$$;

CREATE FUNCTION teamflow_rpc.notify(org uuid, project uuid, recipient uuid, message text)
RETURNS void LANGUAGE sql SET search_path = '' AS $$
 INSERT INTO teamflow.notifications(organization_id,project_id,user_id,message)
 SELECT org,project,recipient,message WHERE recipient IS NOT NULL AND EXISTS
 (SELECT 1 FROM teamflow.organization_members WHERE organization_id=org AND user_id=recipient)
$$;

CREATE FUNCTION teamflow_rpc.actor() RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
<<actor>>
DECLARE subject uuid := auth.uid(); claims jsonb := auth.jwt(); managed auth.users%ROWTYPE;
 app teamflow.users%ROWTYPE; email text; display_name text;
BEGIN
 IF subject IS NULL OR claims->>'role' IS DISTINCT FROM 'authenticated'
    OR coalesce((claims->>'exp')::bigint,0)<=extract(epoch FROM now()) THEN
   PERFORM teamflow_rpc.fail(401,'Authentication is required or has expired');
 END IF;
 SELECT * INTO managed FROM auth.users WHERE id=subject;
 IF NOT FOUND OR managed.email_confirmed_at IS NULL OR managed.deleted_at IS NOT NULL
    OR managed.banned_until>now() OR coalesce(managed.is_anonymous,false)
    OR NOT EXISTS(SELECT 1 FROM auth.sessions WHERE id=(claims->>'session_id')::uuid
        AND user_id=subject AND (not_after IS NULL OR not_after>now())) THEN
   PERFORM teamflow_rpc.fail(401,'Authentication is required or has expired');
 END IF;
 email := lower(btrim(managed.email));
 IF email IS NULL OR email='' THEN PERFORM teamflow_rpc.fail(401,'A confirmed email is required'); END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(email,0));
 SELECT * INTO app FROM teamflow.users WHERE supabase_subject=subject FOR UPDATE;
 IF FOUND THEN
   IF NOT app.enabled THEN PERFORM teamflow_rpc.fail(401,'Account is unavailable'); END IF;
   IF app.email<>email THEN PERFORM teamflow_rpc.fail(409,'Contact support to update the account email'); END IF;
   RETURN app.id;
 END IF;
 SELECT * INTO app FROM teamflow.users WHERE users.email=actor.email FOR UPDATE;
 IF FOUND THEN
   IF NOT app.enabled OR app.supabase_subject IS NOT NULL THEN
     PERFORM teamflow_rpc.fail(401,'Account is unavailable');
   END IF;
   UPDATE teamflow.users SET supabase_subject=subject,password_hash=NULL,email_verified=true WHERE id=app.id;
   DELETE FROM teamflow.refresh_tokens WHERE user_id=app.id;
   DELETE FROM teamflow.password_reset_tokens WHERE user_id=app.id;
   DELETE FROM teamflow.email_verification_tokens WHERE user_id=app.id;
   PERFORM teamflow_rpc.audit(app.id,NULL,'ACCOUNT_LINKED_TO_SUPABASE','USER',app.id);
 ELSE
   display_name := left(coalesce(nullif(btrim(managed.raw_user_meta_data->>'name'),''),split_part(email,'@',1)),100);
   INSERT INTO teamflow.users(email,name,supabase_subject,email_verified)
   VALUES(email,display_name,subject,true) RETURNING * INTO app;
   PERFORM teamflow_rpc.audit(app.id,NULL,'ACCOUNT_REGISTERED','USER',app.id);
 END IF;
 RETURN app.id;
END $$;

CREATE FUNCTION teamflow_rpc.org_role(actor uuid, org uuid, permission text DEFAULT 'READ')
RETURNS text LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE role text; archived timestamptz;
BEGIN
 SELECT m.role,o.archived_at INTO role,archived FROM teamflow.organization_members m
 JOIN teamflow.organizations o ON o.id=m.organization_id WHERE m.user_id=actor AND m.organization_id=org;
 IF role IS NULL OR NOT (permission='READ' OR (permission='MANAGE' AND role IN ('OWNER','ADMIN'))
   OR (permission='CREATE' AND role<>'VIEWER') OR (permission='OWNER' AND role='OWNER')) THEN
   PERFORM teamflow_rpc.fail(403,'You do not have permission for this action');
 END IF;
 IF permission<>'READ' AND archived IS NOT NULL THEN PERFORM teamflow_rpc.fail(409,'Organization is archived'); END IF;
 RETURN role;
END $$;

CREATE FUNCTION teamflow_rpc.visible(actor uuid, org uuid, project uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path = '' AS $$
 SELECT EXISTS(SELECT 1 FROM teamflow.projects p JOIN teamflow.organization_members om ON
 om.organization_id=p.organization_id AND om.user_id=actor WHERE p.organization_id=org AND p.id=project
 AND (p.visibility='ORGANIZATION' OR om.role IN ('OWNER','ADMIN') OR EXISTS
 (SELECT 1 FROM teamflow.project_members pm WHERE pm.organization_id=org AND pm.project_id=project AND pm.user_id=actor)))
$$;

CREATE FUNCTION teamflow_rpc.project_role(actor uuid, org uuid, project uuid, permission text DEFAULT 'READ')
RETURNS text LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE role text := teamflow_rpc.org_role(actor,org); member_role text;
BEGIN
 IF NOT teamflow_rpc.visible(actor,org,project) THEN PERFORM teamflow_rpc.fail(404,'Project not found'); END IF;
 IF permission='READ' THEN RETURN role; END IF;
 IF EXISTS(SELECT 1 FROM teamflow.organizations WHERE id=org AND archived_at IS NOT NULL)
 OR EXISTS(SELECT 1 FROM teamflow.projects WHERE organization_id=org AND id=project AND status='ARCHIVED') THEN
   PERFORM teamflow_rpc.fail(409,'This workspace or project is archived');
 END IF;
 SELECT pm.role INTO member_role FROM teamflow.project_members pm WHERE organization_id=org AND project_id=project AND user_id=actor;
 IF role='VIEWER' OR NOT coalesce((role IN ('OWNER','ADMIN') OR member_role='PROJECT_MANAGER'
   OR (permission='TASK' AND member_role='CONTRIBUTOR')),false) THEN
   PERFORM teamflow_rpc.fail(403,'You do not have permission for this action');
 END IF;
 RETURN role;
END $$;

CREATE FUNCTION teamflow_rpc.org_json(actor uuid, org uuid) RETURNS jsonb LANGUAGE sql STABLE SET search_path = '' AS $$
 SELECT to_jsonb(x) FROM (SELECT o.id,o.name,o.description,o.logo_url,m.role,o.archived_at FROM teamflow.organizations o
 JOIN teamflow.organization_members m ON m.organization_id=o.id WHERE o.id=org AND m.user_id=actor) x
$$;
CREATE FUNCTION teamflow_rpc.project_json(actor uuid, org uuid, project uuid) RETURNS jsonb LANGUAGE sql STABLE SET search_path = '' AS $$
 SELECT to_jsonb(x) FROM (SELECT p.id,p.organization_id,p.name,p.project_key,p.description,p.status,p.visibility,p.priority,
 p.start_date,p.due_date,p.created_at,(SELECT pm.role FROM teamflow.project_members pm WHERE pm.organization_id=org
 AND pm.project_id=p.id AND pm.user_id=actor) project_role FROM teamflow.projects p WHERE p.organization_id=org AND p.id=project) x
$$;
CREATE FUNCTION teamflow_rpc.task_json(org uuid, project uuid, task uuid) RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE result jsonb;
BEGIN
 SELECT to_jsonb(x) INTO result FROM (SELECT t.id,t.organization_id,t.project_id,p.project_key||'-'||t.task_number identifier,
 t.task_number,t.title,t.description,t.status,t.priority,t.reporter_id,t.assignee_id,u.name assignee_name,t.due_date,
 t.estimated_effort,t.position,t.version,t.created_at,t.updated_at,t.completed_at FROM teamflow.tasks t JOIN teamflow.projects p
 ON p.organization_id=t.organization_id AND p.id=t.project_id LEFT JOIN teamflow.users u ON u.id=t.assignee_id
 WHERE t.organization_id=org AND t.project_id=project AND t.id=task AND t.deleted_at IS NULL) x;
 IF result IS NULL THEN PERFORM teamflow_rpc.fail(404,'Task not found'); END IF;
 RETURN result;
END $$;

CREATE FUNCTION teamflow_rpc.assignee(org uuid, project uuid, target uuid) RETURNS void LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
 IF target IS NOT NULL AND NOT EXISTS(SELECT 1 FROM teamflow.project_members pm JOIN teamflow.organization_members om
 ON om.organization_id=pm.organization_id AND om.user_id=pm.user_id WHERE pm.organization_id=org AND pm.project_id=project
 AND pm.user_id=target AND pm.role<>'VIEWER' AND om.role<>'VIEWER') THEN
   PERFORM teamflow_rpc.fail(400,'Assignee must be a contributing member of this project');
 END IF;
END $$;

CREATE TABLE teamflow_rpc.email_outbox (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid NOT NULL REFERENCES teamflow.organizations(id),
 invitation_id uuid NOT NULL REFERENCES teamflow.organization_invitations(id), recipient text NOT NULL,
 token text NOT NULL, status text NOT NULL DEFAULT 'PENDING' CHECK(status IN ('PENDING','SENT')),
 created_at timestamptz NOT NULL DEFAULT now(), sent_at timestamptz
);
ALTER TABLE teamflow_rpc.email_outbox ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON teamflow_rpc.email_outbox FROM PUBLIC,anon,authenticated,service_role;

-- SECURITY DEFINER is intentional: callers have no direct access to private app/Auth tables.
-- Identity comes only from the verified JWT and managed session; no actor or role is accepted from input.
CREATE FUNCTION teamflow_rpc.dispatch(request jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' SET statement_timeout = '8s' AS $$
<<dispatch>>
DECLARE actor uuid; method text := request->>'method'; path text[] := string_to_array(trim(both '/' FROM request->>'path'),'/');
 b jsonb := coalesce(request->'body','{}'); q jsonb := coalesce(request->'query','{}'); org uuid; project uuid; task uuid; target uuid;
 id uuid; role text; existing text; action text; result jsonb; old jsonb; items jsonb; total bigint;
 page integer := greatest(0,least(100000,coalesce((request->'query'->>'page')::integer,0)));
 size integer := greatest(1,least(100,coalesce((request->'query'->>'size')::integer,30)));
 name text; description text; status text; priority text; visibility text; project_key text; email text;
 assignee uuid; version bigint; position integer; number bigint; due_date date; start_date date; effort numeric;
 before_id uuid; ids uuid[]; n integer; found_task teamflow.tasks%ROWTYPE; invitation teamflow.organization_invitations%ROWTYPE;
 comment teamflow.task_comments%ROWTYPE; token text; code text; message text;
BEGIN
 actor := teamflow_rpc.actor();
 IF length(coalesce(q->>'search',''))>200 THEN PERFORM teamflow_rpc.fail(400,'Search is too long'); END IF;
 IF method NOT IN ('GET','POST','PATCH','DELETE') OR array_length(path,1) IS NULL THEN
   PERFORM teamflow_rpc.fail(404,'Route not found');
 END IF;
 IF path=ARRAY['auth','me'] THEN
   IF method='PATCH' THEN
     name := btrim(teamflow_rpc.required(b,'name',100));
     UPDATE teamflow.users SET name=dispatch.name WHERE id=actor;
   ELSIF method<>'GET' THEN PERFORM teamflow_rpc.fail(404,'Route not found'); END IF;
   SELECT jsonb_build_object('id',u.id,'email',u.email,'name',u.name,'emailVerified',true) INTO result FROM teamflow.users u WHERE u.id=actor;
   RETURN teamflow_rpc.reply(result);
 END IF;
 IF path=ARRAY['invitations','respond'] AND method='POST' THEN
   token := teamflow_rpc.required(b,'token',100);
   IF jsonb_typeof(b->'accept') IS DISTINCT FROM 'boolean' THEN PERFORM teamflow_rpc.fail(400,'Choose accept or decline'); END IF;
   SELECT * INTO invitation FROM teamflow.organization_invitations i WHERE i.token_hash=encode(sha256(convert_to(token,'UTF8')),'hex')
     AND i.status='PENDING' AND i.expires_at>now();
   IF NOT FOUND THEN PERFORM teamflow_rpc.fail(400,'Invitation is invalid or expired'); END IF;
   org := invitation.organization_id;
   PERFORM 1 FROM teamflow.organizations WHERE organizations.id=org FOR UPDATE;
   IF invitation.email<>(SELECT u.email FROM teamflow.users u WHERE u.id=actor) THEN PERFORM teamflow_rpc.fail(403,'Sign in with the invited email'); END IF;
   IF EXISTS(SELECT 1 FROM teamflow.organizations WHERE organizations.id=org AND archived_at IS NOT NULL) THEN PERFORM teamflow_rpc.fail(409,'Organization is archived'); END IF;
   UPDATE teamflow.organization_invitations SET status=CASE WHEN (b->>'accept')::boolean THEN 'ACCEPTED' ELSE 'REJECTED' END
   WHERE organization_invitations.id=invitation.id AND organization_id=org AND organization_invitations.status='PENDING' AND expires_at>now();
   IF NOT FOUND THEN PERFORM teamflow_rpc.fail(409,'Invitation has already been processed'); END IF;
   IF (b->>'accept')::boolean THEN
     INSERT INTO teamflow.organization_members(organization_id,user_id,role) VALUES(org,actor,invitation.role) ON CONFLICT DO NOTHING;
   END IF;
   PERFORM teamflow_rpc.audit(actor,org,CASE WHEN (b->>'accept')::boolean THEN 'MEMBER_JOINED' ELSE 'INVITATION_REJECTED' END,'INVITATION',invitation.id);
   RETURN teamflow_rpc.reply(jsonb_build_object('organizationId',org));
 END IF;
 IF path[1]<>'organizations' THEN PERFORM teamflow_rpc.fail(404,'Route not found'); END IF;
 IF path=ARRAY['organizations'] OR path=ARRAY['organizations','default'] THEN
   IF path=ARRAY['organizations'] AND method='GET' THEN
     SELECT coalesce(jsonb_agg(teamflow_rpc.org_json(actor,o.id) ORDER BY o.created_at,o.id),'[]') INTO result
     FROM teamflow.organizations o JOIN teamflow.organization_members m ON m.organization_id=o.id WHERE m.user_id=actor;
     RETURN teamflow_rpc.reply(result);
   END IF;
   IF method<>'POST' THEN PERFORM teamflow_rpc.fail(404,'Route not found'); END IF;
   IF path[2]='default' THEN
     SELECT o.id INTO org FROM teamflow.organizations o JOIN teamflow.organization_members m ON m.organization_id=o.id
     WHERE m.user_id=actor AND o.archived_at IS NULL ORDER BY o.created_at,o.id LIMIT 1;
     IF org IS NOT NULL THEN RETURN teamflow_rpc.reply(teamflow_rpc.org_json(actor,org)); END IF;
     SELECT left(u.name||'''s workspace',100) INTO name FROM teamflow.users u WHERE u.id=actor; description := '';
   ELSE
     name := btrim(teamflow_rpc.required(b,'name',100)); description := teamflow_rpc.required(b,'description',2000,0);
   END IF;
   INSERT INTO teamflow.organizations(name,description,created_by) VALUES(name,description,actor) RETURNING organizations.id INTO org;
   INSERT INTO teamflow.organization_members(organization_id,user_id,role) VALUES(org,actor,'OWNER');
   PERFORM teamflow_rpc.audit(actor,org,'ORGANIZATION_CREATED','ORGANIZATION',org);
   RETURN teamflow_rpc.reply(teamflow_rpc.org_json(actor,org),CASE WHEN path[2]='default' THEN 200 ELSE 201 END);
 END IF;
 org := path[2]::uuid;
 -- Serializes membership, board and project writes within this tenant, matching Java transactions.
 IF method<>'GET' THEN
   PERFORM 1 FROM teamflow.organizations WHERE organizations.id=org FOR UPDATE;
   IF NOT FOUND THEN PERFORM teamflow_rpc.fail(404,'Organization not found'); END IF;
 END IF;
 role := teamflow_rpc.org_role(actor,org);
 IF array_length(path,1)=2 THEN
   IF method='GET' THEN RETURN teamflow_rpc.reply(teamflow_rpc.org_json(actor,org)); END IF;
   IF method='PATCH' THEN
     PERFORM teamflow_rpc.org_role(actor,org,'MANAGE');
     name := btrim(teamflow_rpc.required(b,'name',100)); description := teamflow_rpc.required(b,'description',2000,0);
     IF b->>'logoUrl' IS NOT NULL AND (length(b->>'logoUrl')>1000 OR b->>'logoUrl'!~'^https://[^[:space:]]+$') THEN PERFORM teamflow_rpc.fail(400,'Logo must be an HTTPS URL'); END IF;
     UPDATE teamflow.organizations SET name=dispatch.name,description=dispatch.description,logo_url=b->>'logoUrl',updated_at=now() WHERE organizations.id=org;
     PERFORM teamflow_rpc.audit(actor,org,'ORGANIZATION_UPDATED','ORGANIZATION',org);
     RETURN teamflow_rpc.reply(teamflow_rpc.org_json(actor,org));
   END IF;
 ELSIF path[3]='archive' AND array_length(path,1)=3 AND method='POST' THEN
   PERFORM teamflow_rpc.org_role(actor,org,'OWNER');
   UPDATE teamflow.organizations SET archived_at=now(),updated_at=now() WHERE organizations.id=org;
   PERFORM teamflow_rpc.audit(actor,org,'ORGANIZATION_ARCHIVED','ORGANIZATION',org); RETURN teamflow_rpc.reply(NULL,204);
 ELSIF path[3]='transfer-ownership' AND array_length(path,1)=3 AND method='POST' THEN
   PERFORM teamflow_rpc.org_role(actor,org,'OWNER'); target := (b->>'userId')::uuid;
   IF target IS NULL OR target=actor THEN PERFORM teamflow_rpc.fail(400,'Choose another member'); END IF;
   UPDATE teamflow.organization_members SET role='OWNER' WHERE organization_id=org AND user_id=target;
   IF NOT FOUND THEN PERFORM teamflow_rpc.fail(404,'Member not found'); END IF;
   UPDATE teamflow.organization_members SET role='ADMIN' WHERE organization_id=org AND user_id=actor;
   PERFORM teamflow_rpc.audit(actor,org,'OWNERSHIP_TRANSFERRED','USER',target); RETURN teamflow_rpc.reply(NULL,204);
 ELSIF path[3]='members' THEN
   IF array_length(path,1)=3 AND method='GET' THEN
     IF q->>'status' IS NOT NULL THEN PERFORM teamflow_rpc.choice(q->>'status',ARRAY['PLANNED','ACTIVE','ON_HOLD','COMPLETED','ARCHIVED']); END IF;
     IF q->>'visibility' IS NOT NULL THEN PERFORM teamflow_rpc.choice(q->>'visibility',ARRAY['ORGANIZATION','PRIVATE']); END IF;
     SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.joined_at,x.user_id),'[]') INTO result FROM
     (SELECT m.user_id,u.name,u.email,m.role,m.joined_at FROM teamflow.organization_members m JOIN teamflow.users u ON u.id=m.user_id WHERE m.organization_id=org) x;
     RETURN teamflow_rpc.reply(result);
   ELSIF array_length(path,1)=4 AND method IN ('PATCH','DELETE') THEN
     target := path[4]::uuid;
     PERFORM teamflow_rpc.org_role(actor,org,CASE WHEN method='DELETE' AND actor=target THEN 'READ' ELSE 'MANAGE' END);
     SELECT m.role INTO existing FROM teamflow.organization_members m WHERE m.organization_id=org AND m.user_id=target;
     IF existing IS NULL THEN PERFORM teamflow_rpc.fail(404,'Member not found'); END IF;
     IF role='ADMIN' AND (existing='OWNER' OR (method='PATCH' AND actor=target)) THEN PERFORM teamflow_rpc.fail(403,'You do not have permission for this action'); END IF;
     IF existing='OWNER' AND (SELECT count(*) FROM teamflow.organization_members m WHERE m.organization_id=org AND m.role='OWNER')<=1 THEN PERFORM teamflow_rpc.fail(409,'The final owner cannot leave or be demoted'); END IF;
     IF method='PATCH' THEN
       status := teamflow_rpc.choice(b->>'role',ARRAY['ADMIN','MEMBER','VIEWER']);
       UPDATE teamflow.organization_members SET role=status WHERE organization_id=org AND user_id=target;
       action := 'MEMBER_ROLE_CHANGED';
     ELSE
       UPDATE teamflow.tasks SET assignee_id=NULL,version=tasks.version+1,updated_at=now() WHERE organization_id=org AND assignee_id=target AND deleted_at IS NULL;
       DELETE FROM teamflow.organization_members WHERE organization_id=org AND user_id=target; action := 'MEMBER_REMOVED';
     END IF;
     PERFORM teamflow_rpc.audit(actor,org,action,'USER',target); RETURN teamflow_rpc.reply(NULL,204);
   END IF;
 ELSIF path[3]='invitations' THEN
   PERFORM teamflow_rpc.org_role(actor,org,'MANAGE');
   IF array_length(path,1)=3 AND method='GET' THEN
     SELECT coalesce(jsonb_agg(to_jsonb(x)),'[]') INTO result FROM (SELECT i.id,i.email,i.role,i.status,i.expires_at,
       (SELECT j.status FROM teamflow_rpc.email_outbox j WHERE j.invitation_id=i.id AND j.organization_id=org) delivery_status
       FROM teamflow.organization_invitations i WHERE i.organization_id=org ORDER BY i.created_at DESC,i.id LIMIT 100) x;
     RETURN teamflow_rpc.reply(result);
   ELSIF array_length(path,1)=3 AND method='POST' THEN
     email := lower(btrim(teamflow_rpc.required(b,'email',254))); status := teamflow_rpc.choice(b->>'role',ARRAY['ADMIN','MEMBER','VIEWER']);
     IF email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' THEN PERFORM teamflow_rpc.fail(400,'Invalid email'); END IF;
     IF EXISTS(SELECT 1 FROM teamflow.organization_members m JOIN teamflow.users u ON u.id=m.user_id WHERE m.organization_id=org AND u.email=dispatch.email) THEN PERFORM teamflow_rpc.fail(409,'This person is already a member'); END IF;
     UPDATE teamflow.organization_invitations SET status='REVOKED' WHERE organization_id=org AND organization_invitations.email=dispatch.email AND organization_invitations.status='PENDING' AND expires_at<=now();
     token := replace(gen_random_uuid()::text,'-','')||replace(gen_random_uuid()::text,'-','');
     INSERT INTO teamflow.organization_invitations(organization_id,email,role,token_hash,invited_by,expires_at)
     VALUES(org,email,status,encode(sha256(convert_to(token,'UTF8')),'hex'),actor,now()+interval '7 days') RETURNING * INTO invitation;
     INSERT INTO teamflow_rpc.email_outbox(organization_id,invitation_id,recipient,token) VALUES(org,invitation.id,email,token);
     PERFORM teamflow_rpc.audit(actor,org,'MEMBER_INVITED','INVITATION',invitation.id);
     RETURN teamflow_rpc.reply(jsonb_build_object('id',invitation.id,'email',email,'role',status,'status','PENDING','expiresAt',invitation.expires_at,'deliveryStatus','PENDING'),201);
   ELSIF array_length(path,1)=4 AND method='DELETE' THEN
     UPDATE teamflow.organization_invitations SET status='REVOKED' WHERE organization_id=org AND organization_invitations.id=path[4]::uuid AND organization_invitations.status='PENDING';
     IF NOT FOUND THEN PERFORM teamflow_rpc.fail(404,'Invitation not found'); END IF;
     PERFORM teamflow_rpc.audit(actor,org,'INVITATION_REVOKED','INVITATION',path[4]::uuid); RETURN teamflow_rpc.reply(NULL,204);
   END IF;
 ELSIF path[3]='email-jobs' AND array_length(path,1)=4 AND method IN ('GET','POST') THEN
   -- Internal delivery API. A manager can access only invitations in their own tenant.
   PERFORM teamflow_rpc.org_role(actor,org,'MANAGE');
   IF method='GET' THEN
     SELECT jsonb_build_object('id',j.id,'recipient',j.recipient,'token',j.token,'status',j.status)
     INTO result FROM teamflow_rpc.email_outbox j JOIN teamflow.organization_invitations i ON i.id=j.invitation_id
     AND i.organization_id=j.organization_id WHERE j.organization_id=org AND j.invitation_id=path[4]::uuid
     AND i.status='PENDING' AND i.expires_at>now();
     IF result IS NULL THEN PERFORM teamflow_rpc.fail(404,'Pending invitation not found'); END IF;
     RETURN teamflow_rpc.reply(result);
   END IF;
   UPDATE teamflow_rpc.email_outbox SET status='SENT',sent_at=now(),token='' WHERE organization_id=org AND invitation_id=path[4]::uuid;
   IF NOT FOUND THEN PERFORM teamflow_rpc.fail(404,'Invitation not found'); END IF;
   RETURN teamflow_rpc.reply(NULL,204);
 END IF;
 -- Project and task routes continue below. Every nested route uses both parent IDs.
 IF path[3]='projects' THEN
   IF array_length(path,1)=3 AND method='GET' THEN
     size := greatest(1,least(100,coalesce((q->>'size')::integer,24)));
     WITH filtered AS (SELECT p.id,p.name,p.due_date,p.created_at FROM teamflow.projects p WHERE p.organization_id=org AND teamflow_rpc.visible(actor,org,p.id)
       AND (coalesce(q->>'search','')='' OR lower(p.name) LIKE '%'||lower(q->>'search')||'%' OR lower(p.project_key) LIKE '%'||lower(q->>'search')||'%')
       AND (q->>'status' IS NULL OR p.status=q->>'status') AND (q->>'visibility' IS NULL OR p.visibility=q->>'visibility')),
     selected AS (SELECT * FROM filtered f ORDER BY CASE WHEN q->>'sort'='name' THEN f.name END,
       CASE WHEN q->>'sort'='dueDate' THEN f.due_date END NULLS LAST,CASE WHEN coalesce(q->>'sort','createdAt') NOT IN ('name','dueDate') THEN f.created_at END DESC,f.id LIMIT size OFFSET page*size)
     SELECT jsonb_build_object('items',coalesce((SELECT jsonb_agg(teamflow_rpc.project_json(actor,org,s.id)) FROM selected s),'[]'),'total',(SELECT count(*) FROM filtered),'page',page,'size',size) INTO result;
     RETURN teamflow_rpc.reply(result);
   END IF;
   IF array_length(path,1)>=4 THEN project := path[4]::uuid; PERFORM teamflow_rpc.project_role(actor,org,project); END IF;
   IF (array_length(path,1)=3 AND method='POST') OR (array_length(path,1)=4 AND method='PATCH') THEN
     IF project IS NULL THEN PERFORM teamflow_rpc.org_role(actor,org,'CREATE'); ELSE PERFORM teamflow_rpc.project_role(actor,org,project,'MANAGE'); END IF;
     name := btrim(teamflow_rpc.required(b,'name',150)); description := teamflow_rpc.required(b,'description',4000,0);
     project_key := teamflow_rpc.required(b,'projectKey',10); IF project_key !~ '^[A-Z][A-Z0-9]{1,9}$' THEN PERFORM teamflow_rpc.fail(400,'Invalid project key'); END IF;
     status := teamflow_rpc.choice(b->>'status',ARRAY['PLANNED','ACTIVE','ON_HOLD','COMPLETED','ARCHIVED']);
     priority := teamflow_rpc.choice(b->>'priority',ARRAY['LOW','MEDIUM','HIGH','URGENT']); visibility := teamflow_rpc.choice(b->>'visibility',ARRAY['ORGANIZATION','PRIVATE']);
     start_date := (b->>'startDate')::date; due_date := (b->>'dueDate')::date;
     IF due_date<start_date THEN PERFORM teamflow_rpc.fail(400,'Due date must be on or after the start date'); END IF;
     IF project IS NULL THEN
       IF status='ARCHIVED' THEN PERFORM teamflow_rpc.fail(400,'Create an active or planned project before archiving'); END IF;
       INSERT INTO teamflow.projects(organization_id,name,project_key,description,status,priority,visibility,start_date,due_date,created_by)
       VALUES(org,name,project_key,description,status,priority,visibility,start_date,due_date,actor) RETURNING projects.id INTO project;
       INSERT INTO teamflow.project_members VALUES(org,project,actor,'PROJECT_MANAGER'); action := 'PROJECT_CREATED';
     ELSE
       SELECT teamflow_rpc.project_json(actor,org,project) INTO old;
       IF old->>'project_key'<>project_key THEN PERFORM teamflow_rpc.fail(400,'Project keys are immutable to preserve task identifiers'); END IF;
       UPDATE teamflow.projects SET name=dispatch.name,description=dispatch.description,status=dispatch.status,priority=dispatch.priority,
       visibility=dispatch.visibility,start_date=dispatch.start_date,due_date=dispatch.due_date,updated_at=now(),archived_at=CASE WHEN dispatch.status='ARCHIVED' THEN now() END
       WHERE organization_id=org AND projects.id=project; action := 'PROJECT_UPDATED';
     END IF;
     PERFORM teamflow_rpc.activity(actor,org,project,NULL,action,name);
     PERFORM teamflow_rpc.audit(actor,org,CASE WHEN action='PROJECT_UPDATED' AND old->>'visibility'<>visibility THEN 'PROJECT_VISIBILITY_CHANGED' ELSE action END,'PROJECT',project);
     RETURN teamflow_rpc.reply(teamflow_rpc.project_json(actor,org,project),CASE WHEN method='POST' THEN 201 ELSE 200 END);
   ELSIF array_length(path,1)=4 AND method='GET' THEN RETURN teamflow_rpc.reply(teamflow_rpc.project_json(actor,org,project));
   ELSIF path[5]='archive' AND array_length(path,1)=5 AND method='POST' THEN
     PERFORM teamflow_rpc.project_role(actor,org,project,'MANAGE');
     UPDATE teamflow.projects SET status='ARCHIVED',archived_at=now(),updated_at=now() WHERE organization_id=org AND projects.id=project;
     PERFORM teamflow_rpc.activity(actor,org,project,NULL,'PROJECT_UPDATED','Project archived');
     PERFORM teamflow_rpc.audit(actor,org,'PROJECT_UPDATED','PROJECT',project); RETURN teamflow_rpc.reply(NULL,204);
   ELSIF path[5]='members' THEN
     IF array_length(path,1)=5 AND method='GET' THEN
       SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.name,x.user_id),'[]') INTO result FROM (SELECT pm.user_id,u.name,u.email,pm.role FROM teamflow.project_members pm JOIN teamflow.users u ON u.id=pm.user_id WHERE pm.organization_id=org AND pm.project_id=project) x;
       RETURN teamflow_rpc.reply(result);
     ELSIF (array_length(path,1)=5 AND method='POST') OR (array_length(path,1)=6 AND method='DELETE') THEN
       PERFORM teamflow_rpc.project_role(actor,org,project,'MANAGE');
       target := CASE WHEN method='POST' THEN (b->>'userId')::uuid ELSE path[6]::uuid END;
       IF target IS NULL OR NOT EXISTS(SELECT 1 FROM teamflow.organization_members WHERE organization_id=org AND user_id=target) THEN PERFORM teamflow_rpc.fail(400,'Choose a member of this organization'); END IF;
       IF method='POST' THEN
         status := teamflow_rpc.choice(b->>'role',ARRAY['PROJECT_MANAGER','CONTRIBUTOR','VIEWER']);
         INSERT INTO teamflow.project_members VALUES(org,project,target,status) ON CONFLICT(organization_id,project_id,user_id) DO UPDATE SET role=EXCLUDED.role;
         action := 'PROJECT_MEMBER_CHANGED';
       ELSE
         UPDATE teamflow.tasks SET assignee_id=NULL,version=tasks.version+1,updated_at=now() WHERE organization_id=org AND project_id=project AND assignee_id=target AND deleted_at IS NULL;
         DELETE FROM teamflow.project_members WHERE organization_id=org AND project_id=project AND user_id=target;
         IF NOT FOUND THEN PERFORM teamflow_rpc.fail(404,'Project member not found'); END IF; action := 'PROJECT_MEMBER_REMOVED';
       END IF;
       PERFORM teamflow_rpc.audit(actor,org,action,'PROJECT',project); RETURN teamflow_rpc.reply(NULL,204);
     END IF;
   END IF;
 END IF;

 IF path[3]='tasks' OR path[5]='tasks' THEN
   IF path[5]='tasks' AND array_length(path,1)>=6 THEN task := path[6]::uuid; result := teamflow_rpc.task_json(org,project,task); END IF;
   IF (path[3]='tasks' AND array_length(path,1)=3 OR path[5]='tasks' AND array_length(path,1)=5) AND method='GET' THEN
     IF q->>'status' IS NOT NULL THEN PERFORM teamflow_rpc.choice(q->>'status',ARRAY['TODO','IN_PROGRESS','IN_REVIEW','BLOCKED','DONE']); END IF;
     IF q->>'priority' IS NOT NULL THEN PERFORM teamflow_rpc.choice(q->>'priority',ARRAY['LOW','MEDIUM','HIGH','URGENT']); END IF;
     IF q->>'overdue' IS NOT NULL THEN PERFORM teamflow_rpc.choice(q->>'overdue',ARRAY['true','false']); END IF;
     size := greatest(1,least(100,coalesce((q->>'size')::integer,50)));
     WITH filtered AS (SELECT t.id,t.project_id,t.title,t.position,t.updated_at,t.due_date FROM teamflow.tasks t JOIN teamflow.projects p ON p.organization_id=t.organization_id AND p.id=t.project_id
       WHERE t.organization_id=org AND (project IS NULL OR t.project_id=project) AND t.deleted_at IS NULL AND teamflow_rpc.visible(actor,org,p.id)
       AND (coalesce(q->>'search','')='' OR lower(t.title) LIKE '%'||lower(q->>'search')||'%' OR lower(p.project_key||'-'||t.task_number) LIKE '%'||lower(q->>'search')||'%')
       AND (q->>'status' IS NULL OR t.status=q->>'status') AND (q->>'priority' IS NULL OR t.priority=q->>'priority')
       AND (q->>'assignee' IS NULL OR t.assignee_id=(q->>'assignee')::uuid)
       AND (coalesce(q->>'overdue','false')<>'true' OR t.due_date<CURRENT_DATE AND t.status<>'DONE')),
     selected AS (SELECT * FROM filtered f ORDER BY CASE WHEN q->>'sort'='title' THEN f.title END,
       CASE WHEN q->>'sort'='dueDate' THEN f.due_date END NULLS LAST,CASE WHEN q->>'sort'='updatedAt' THEN f.updated_at END DESC,
       CASE WHEN coalesce(q->>'sort','position') NOT IN ('title','dueDate','updatedAt') THEN f.position END,f.id LIMIT size OFFSET page*size)
     SELECT jsonb_build_object('items',coalesce((SELECT jsonb_agg(teamflow_rpc.task_json(org,s.project_id,s.id)) FROM selected s),'[]'),'total',(SELECT count(*) FROM filtered),'page',page,'size',size) INTO result;
     RETURN teamflow_rpc.reply(result);
   ELSIF path[5]='tasks' AND array_length(path,1)=6 AND method='GET' THEN RETURN teamflow_rpc.reply(result);
   ELSIF path[5]='tasks' AND ((array_length(path,1)=5 AND method='POST') OR (array_length(path,1)=6 AND method='PATCH')) THEN
     PERFORM teamflow_rpc.project_role(actor,org,project,'TASK'); old := result;
     name := btrim(teamflow_rpc.required(b,'title',200)); description := teamflow_rpc.required(b,'description',10000,0);
     status := teamflow_rpc.choice(b->>'status',ARRAY['TODO','IN_PROGRESS','IN_REVIEW','BLOCKED','DONE']); priority := teamflow_rpc.choice(b->>'priority',ARRAY['LOW','MEDIUM','HIGH','URGENT']);
     assignee := (b->>'assigneeId')::uuid; PERFORM teamflow_rpc.assignee(org,project,assignee); due_date := (b->>'dueDate')::date; effort := (b->>'estimatedEffort')::numeric;
     IF (b->>'version')::bigint<0 THEN PERFORM teamflow_rpc.fail(400,'Invalid task version'); END IF;
     IF effort<0 OR effort>999999.99 THEN PERFORM teamflow_rpc.fail(400,'Invalid estimated effort'); END IF;
     SELECT coalesce(max(t.position),-1)+1 INTO position FROM teamflow.tasks t WHERE organization_id=org AND project_id=project AND t.status=dispatch.status AND deleted_at IS NULL;
     IF task IS NULL THEN
       UPDATE teamflow.projects SET next_task_number=next_task_number+1 WHERE organization_id=org AND projects.id=project RETURNING next_task_number-1 INTO number;
       INSERT INTO teamflow.tasks(organization_id,project_id,task_number,title,description,status,priority,reporter_id,assignee_id,due_date,estimated_effort,position,completed_at)
       VALUES(org,project,number,name,description,status,priority,actor,assignee,due_date,effort,position,CASE WHEN status='DONE' THEN now() END) RETURNING tasks.id INTO task;
       action := 'TASK_CREATED';
     ELSE
       version := (b->>'version')::bigint;
       IF version IS NULL OR version<0 THEN PERFORM teamflow_rpc.fail(400,'A task version is required'); END IF;
       UPDATE teamflow.tasks SET title=name,description=dispatch.description,status=dispatch.status,priority=dispatch.priority,
       assignee_id=assignee,due_date=dispatch.due_date,estimated_effort=effort,position=CASE WHEN tasks.status=dispatch.status THEN tasks.position ELSE dispatch.position END,
       version=tasks.version+1,updated_at=now(),completed_at=CASE WHEN dispatch.status='DONE' THEN coalesce(tasks.completed_at,now()) END
       WHERE organization_id=org AND project_id=project AND tasks.id=task AND tasks.version=dispatch.version AND deleted_at IS NULL;
       IF NOT FOUND THEN PERFORM teamflow_rpc.fail(409,'This task changed while you were editing. Reload it and try again'); END IF;
       action := 'TASK_UPDATED';
       IF old->>'status'<>status THEN
         PERFORM teamflow_rpc.activity(actor,org,project,task,'TASK_STATUS_CHANGED',old->>'status'||' → '||status);
         IF (old->>'assignee_id')::uuid IS DISTINCT FROM actor THEN PERFORM teamflow_rpc.notify(org,project,(old->>'assignee_id')::uuid,'An assigned task changed status'); END IF;
       END IF;
       IF old->>'priority'<>priority THEN PERFORM teamflow_rpc.activity(actor,org,project,task,'TASK_PRIORITY_CHANGED',old->>'priority'||' → '||priority); END IF;
       IF (old->>'assignee_id')::uuid IS DISTINCT FROM assignee THEN PERFORM teamflow_rpc.activity(actor,org,project,task,'TASK_ASSIGNED','Assignee updated'); END IF;
     END IF;
     PERFORM teamflow_rpc.activity(actor,org,project,task,action,name);
     IF assignee IS DISTINCT FROM actor AND (method='POST' OR (old->>'assignee_id')::uuid IS DISTINCT FROM assignee) THEN PERFORM teamflow_rpc.notify(org,project,assignee,'A task has been assigned to you'); END IF;
     RETURN teamflow_rpc.reply(teamflow_rpc.task_json(org,project,task),CASE WHEN method='POST' THEN 201 ELSE 200 END);
   ELSIF path[5]='tasks' AND array_length(path,1)=6 AND method='DELETE' THEN
     PERFORM teamflow_rpc.project_role(actor,org,project,'TASK'); version := (q->>'version')::bigint;
     IF version IS NULL OR version<0 THEN PERFORM teamflow_rpc.fail(400,'A task version is required'); END IF;
     UPDATE teamflow.tasks SET deleted_at=now(),updated_at=now(),version=tasks.version+1 WHERE organization_id=org AND project_id=project AND tasks.id=task AND tasks.version=dispatch.version AND deleted_at IS NULL;
     IF NOT FOUND THEN PERFORM teamflow_rpc.fail(409,'Task changed. Reload before deleting'); END IF;
     PERFORM teamflow_rpc.activity(actor,org,project,task,'TASK_DELETED','Task moved to retained storage'); RETURN teamflow_rpc.reply(NULL,204);
   ELSIF path[5]='tasks' AND path[7] IN ('move','status') AND array_length(path,1)=7 AND method='PATCH' THEN
     PERFORM teamflow_rpc.project_role(actor,org,project,'TASK'); old := result; version := (b->>'version')::bigint;
     IF version IS NULL OR version<0 THEN PERFORM teamflow_rpc.fail(400,'A task version is required'); END IF;
     IF (old->>'version')::bigint<>version THEN PERFORM teamflow_rpc.fail(409,'The board changed. Refresh and try again'); END IF;
     status := teamflow_rpc.choice(b->>'status',ARRAY['TODO','IN_PROGRESS','IN_REVIEW','BLOCKED','DONE']); before_id := (b->>'beforeId')::uuid;
     SELECT coalesce(array_agg(t.id ORDER BY t.position,t.id),'{}'::uuid[]) INTO ids FROM teamflow.tasks t WHERE organization_id=org AND project_id=project AND t.status=dispatch.status AND deleted_at IS NULL AND t.id<>task;
     position := CASE WHEN before_id IS NULL THEN cardinality(ids)+1 ELSE array_position(ids,before_id) END;
     IF position IS NULL THEN PERFORM teamflow_rpc.fail(400,'The target card is not in this project and column'); END IF;
     ids := ids[1:position-1]||ARRAY[task]||ids[position:cardinality(ids)];
     FOR n IN 1..cardinality(ids) LOOP
       UPDATE teamflow.tasks SET position=n-1,version=tasks.version+1,updated_at=now() WHERE organization_id=org AND project_id=project AND tasks.id=ids[n] AND tasks.id<>task AND tasks.position<>n-1;
     END LOOP;
     UPDATE teamflow.tasks SET status=dispatch.status,position=dispatch.position-1,version=tasks.version+1,updated_at=now(),completed_at=CASE WHEN dispatch.status='DONE' THEN coalesce(tasks.completed_at,now()) END
     WHERE organization_id=org AND project_id=project AND tasks.id=task AND tasks.version=dispatch.version;
     PERFORM teamflow_rpc.activity(actor,org,project,task,'TASK_MOVED',old->>'status'||' → '||status);
     IF old->>'status'<>status AND (old->>'assignee_id')::uuid IS DISTINCT FROM actor THEN PERFORM teamflow_rpc.notify(org,project,(old->>'assignee_id')::uuid,'An assigned task changed status'); END IF;
     RETURN teamflow_rpc.reply(teamflow_rpc.task_json(org,project,task));
   ELSIF path[7]='comments' AND array_length(path,1) IN (7,8) THEN
     IF array_length(path,1)=7 AND method='GET' THEN
       SELECT count(*) INTO total FROM teamflow.task_comments c WHERE c.organization_id=org AND c.project_id=project AND c.task_id=task;
       SELECT coalesce(jsonb_agg(to_jsonb(x)),'[]') INTO items FROM (SELECT c.id,c.author_id,u.name author_name,c.body,c.created_at,c.updated_at FROM teamflow.task_comments c JOIN teamflow.users u ON u.id=c.author_id WHERE c.organization_id=org AND c.project_id=project AND c.task_id=task ORDER BY c.created_at,c.id LIMIT size OFFSET page*size) x;
       RETURN teamflow_rpc.reply(jsonb_build_object('items',items,'total',total,'page',page,'size',size));
     END IF;
     PERFORM teamflow_rpc.project_role(actor,org,project,'TASK');
     IF array_length(path,1)=8 THEN
       SELECT * INTO comment FROM teamflow.task_comments c WHERE c.organization_id=org AND c.project_id=project AND c.task_id=task AND c.id=path[8]::uuid;
       IF NOT FOUND THEN PERFORM teamflow_rpc.fail(404,'Comment not found'); END IF;
     END IF;
     IF array_length(path,1)=7 AND method='POST' THEN
       name := btrim(teamflow_rpc.required(b,'body',5000));
       INSERT INTO teamflow.task_comments(organization_id,project_id,task_id,author_id,body) VALUES(org,project,task,actor,name) RETURNING * INTO comment; action := 'COMMENT_ADDED';
       FOR target IN SELECT DISTINCT recipient FROM (VALUES ((result->>'reporter_id')::uuid),((result->>'assignee_id')::uuid)) v(recipient) WHERE recipient IS NOT NULL AND recipient<>actor LOOP
         PERFORM teamflow_rpc.notify(org,project,target,'A comment was added to a relevant task');
       END LOOP;
     ELSIF array_length(path,1)=8 AND method='PATCH' THEN
       IF comment.author_id<>actor THEN PERFORM teamflow_rpc.fail(403,'Only the author can edit this comment'); END IF;
       name := btrim(teamflow_rpc.required(b,'body',5000)); UPDATE teamflow.task_comments SET body=name,updated_at=now() WHERE task_comments.id=comment.id RETURNING * INTO comment; action := 'COMMENT_EDITED';
     ELSIF array_length(path,1)=8 AND method='DELETE' THEN
       IF comment.author_id<>actor AND role NOT IN ('OWNER','ADMIN') THEN PERFORM teamflow_rpc.fail(403,'You do not have permission for this action'); END IF;
       DELETE FROM teamflow.task_comments WHERE task_comments.id=comment.id; action := 'COMMENT_DELETED';
     ELSE PERFORM teamflow_rpc.fail(404,'Route not found'); END IF;
     PERFORM teamflow_rpc.activity(actor,org,project,task,action,'Comment updated');
     IF method='DELETE' THEN RETURN teamflow_rpc.reply(NULL,204); END IF;
     RETURN teamflow_rpc.reply(jsonb_build_object('id',comment.id,'author_id',comment.author_id,'author_name',(SELECT u.name FROM teamflow.users u WHERE u.id=comment.author_id),'body',comment.body,'created_at',comment.created_at,'updated_at',comment.updated_at),CASE WHEN method='POST' THEN 201 ELSE 200 END);
   END IF;
 END IF;
 IF (path[3]='dashboard' AND array_length(path,1)=3 OR path[5]='dashboard' AND array_length(path,1)=5) AND method='GET' THEN
   RETURN teamflow_rpc.reply(teamflow_rpc.dashboard(actor,org,project));
 END IF;
 IF (path[3]='activity' AND array_length(path,1)=3 OR path[5]='activity' AND array_length(path,1)=5 OR path[7]='activity' AND array_length(path,1)=7) AND method='GET' THEN
   RETURN teamflow_rpc.reply(teamflow_rpc.activities(actor,org,project,task,page,size));
 END IF;
 IF path[3]='notifications' THEN
   IF array_length(path,1)=3 AND method='GET' THEN
     SELECT count(*) INTO total FROM teamflow.notifications n WHERE n.organization_id=org AND n.user_id=actor AND (n.project_id IS NULL OR teamflow_rpc.visible(actor,org,n.project_id));
     SELECT coalesce(jsonb_agg(to_jsonb(x)),'[]') INTO items FROM (SELECT n.id,n.message,n.project_id,n.read_at,n.created_at FROM teamflow.notifications n WHERE n.organization_id=org AND n.user_id=actor AND (n.project_id IS NULL OR teamflow_rpc.visible(actor,org,n.project_id)) ORDER BY n.created_at DESC,n.id LIMIT size OFFSET page*size) x;
     RETURN teamflow_rpc.reply(jsonb_build_object('items',items,'total',total,'page',page,'size',size));
   ELSIF method='PATCH' AND (array_length(path,1)=4 AND path[4]='read-all' OR array_length(path,1)=5 AND path[5]='read') THEN
     UPDATE teamflow.notifications SET read_at=now() WHERE organization_id=org AND user_id=actor AND (path[4]='read-all' OR notifications.id=path[4]::uuid);
     RETURN teamflow_rpc.reply(NULL,204);
   END IF;
 END IF;
 IF path[3]='audit' AND array_length(path,1)=3 AND method='GET' THEN
   PERFORM teamflow_rpc.org_role(actor,org,'MANAGE');
   SELECT count(*) INTO total FROM teamflow.audit_logs WHERE organization_id=org;
   SELECT coalesce(jsonb_agg(to_jsonb(x)),'[]') INTO items FROM (SELECT a.id,a.actor_id,a.action,a.resource_type,a.resource_id,a.created_at FROM teamflow.audit_logs a WHERE organization_id=org ORDER BY a.created_at DESC,a.id LIMIT size OFFSET page*size) x;
   RETURN teamflow_rpc.reply(jsonb_build_object('items',items,'total',total,'page',page,'size',size));
 END IF;
 PERFORM teamflow_rpc.fail(404,'Route not found');
 RETURN NULL;
EXCEPTION
 WHEN SQLSTATE 'PT400' OR SQLSTATE 'PT401' OR SQLSTATE 'PT403' OR SQLSTATE 'PT404' OR SQLSTATE 'PT409' THEN
   GET STACKED DIAGNOSTICS code=RETURNED_SQLSTATE,message=MESSAGE_TEXT;
   RETURN jsonb_build_object('status',substr(code,3)::integer,'body',jsonb_build_object('detail',message));
 WHEN unique_violation THEN RETURN jsonb_build_object('status',409,'body',jsonb_build_object('detail','A record with these details already exists'));
 WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow OR numeric_value_out_of_range OR check_violation OR not_null_violation OR foreign_key_violation OR string_data_right_truncation THEN
   RETURN jsonb_build_object('status',400,'body',jsonb_build_object('detail','Invalid request details'));
END $$;

CREATE FUNCTION teamflow_rpc.activities(actor uuid, org uuid, project uuid, task uuid, page integer, size integer) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
 WITH filtered AS (SELECT a.id,a.project_id,a.task_id,u.name actor_name,a.action,a.detail,a.created_at FROM teamflow.task_activity a JOIN teamflow.users u ON u.id=a.actor_id
 WHERE a.organization_id=org AND (project IS NULL OR a.project_id=project) AND (task IS NULL OR a.task_id=task) AND teamflow_rpc.visible(actor,org,a.project_id)),
 selected AS (SELECT * FROM filtered ORDER BY created_at DESC,id LIMIT size OFFSET page*size)
 SELECT jsonb_build_object('items',coalesce((SELECT jsonb_agg(to_jsonb(x)) FROM selected x),'[]'),'total',(SELECT count(*) FROM filtered),'page',page,'size',size)
$$;

CREATE FUNCTION teamflow_rpc.dashboard(actor uuid, org uuid, project uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
 WITH projects AS (SELECT p.* FROM teamflow.projects p WHERE p.organization_id=org AND (project IS NULL OR p.id=project) AND teamflow_rpc.visible(actor,org,p.id)),
 tasks AS (SELECT t.* FROM teamflow.tasks t JOIN projects p ON p.id=t.project_id AND p.organization_id=t.organization_id WHERE t.deleted_at IS NULL),
 stats AS (SELECT count(*) total_tasks,count(*) FILTER(WHERE status='DONE') completed_tasks,count(*) FILTER(WHERE status='IN_PROGRESS') in_progress_tasks,
 count(*) FILTER(WHERE status='BLOCKED') blocked_tasks,count(*) FILTER(WHERE due_date<CURRENT_DATE AND status<>'DONE') overdue_tasks,
 count(*) FILTER(WHERE assignee_id=actor AND status<>'DONE') my_tasks FROM tasks),
 status AS (SELECT status name,count(*) value FROM tasks GROUP BY status ORDER BY status),
 priority AS (SELECT priority name,count(*) value FROM tasks GROUP BY priority ORDER BY priority),
 workload AS (SELECT coalesce(u.name,'Unassigned') name,count(*) value FROM tasks t LEFT JOIN teamflow.users u ON u.id=t.assignee_id WHERE t.status<>'DONE' GROUP BY t.assignee_id,u.name ORDER BY value DESC,name LIMIT 20),
 trend AS (SELECT to_char(completed_at AT TIME ZONE 'UTC','YYYY-MM-DD') name,count(*) value FROM tasks WHERE completed_at>=now()-interval '30 days' GROUP BY 1 ORDER BY 1),
 progress AS (SELECT p.id,p.name,count(t.id) total,count(t.id) FILTER(WHERE t.status='DONE') completed FROM projects p LEFT JOIN tasks t ON t.project_id=p.id GROUP BY p.id,p.name,p.created_at ORDER BY p.created_at DESC,p.id LIMIT 12)
 SELECT jsonb_build_object('stats',(SELECT to_jsonb(s)||jsonb_build_object('total_projects',(SELECT count(*) FROM projects WHERE status<>'ARCHIVED'),'members',(SELECT count(*) FROM teamflow.organization_members WHERE organization_id=org)) FROM stats s),
 'status',coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM status s),'[]'),'priority',coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM priority s),'[]'),
 'workload',coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM workload s),'[]'),'completed_over_time',coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM trend s),'[]'),
 'projects',coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM progress s),'[]'),'activity',teamflow_rpc.activities(actor,org,project,NULL,0,10)->'items')
$$;

CREATE FUNCTION public.teamflow_api(request jsonb) RETURNS jsonb
LANGUAGE sql SECURITY INVOKER SET search_path = '' AS $$ SELECT teamflow_rpc.dispatch(request) $$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA teamflow_rpc FROM PUBLIC,anon,authenticated,service_role;
GRANT USAGE ON SCHEMA teamflow_rpc TO authenticated;
GRANT EXECUTE ON FUNCTION teamflow_rpc.dispatch(jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.teamflow_api(jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.teamflow_api(jsonb) TO authenticated;
NOTIFY pgrst, 'reload schema';
