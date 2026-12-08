-- Bind Supabase Auth identities to the existing capability-synced workspaces.
-- Linked-device RPCs and their capability checks remain unchanged. Account
-- access only provisions a device in a workspace the authenticated user has
-- explicitly bound; all ledger reads/writes still flow through bd_sync.

create table if not exists public.bd_account_workspaces (
  user_id uuid primary key references auth.users(id) on delete cascade,
  workspace_id uuid not null references public.bd_workspaces(id) on delete cascade,
  created_at timestamptz not null default now()
);

create index if not exists bd_account_workspaces_workspace_idx
  on public.bd_account_workspaces(workspace_id);

alter table public.bd_account_workspaces enable row level security;
revoke all on public.bd_account_workspaces from public, anon, authenticated;

create or replace function public.bd_account_get_workspace()
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_workspace_id uuid;
  v_name text;
begin
  if v_user_id is null then raise exception 'authentication_required'; end if;
  select w.id, w.name into v_workspace_id, v_name
    from public.bd_account_workspaces a
    join public.bd_workspaces w on w.id = a.workspace_id
   where a.user_id = v_user_id;
  if not found then return null; end if;
  return jsonb_build_object('workspace_id', v_workspace_id, 'workspace_name', v_name);
end
$$;

create or replace function public.bd_account_create_workspace(
  p_name text,
  p_device_id uuid,
  p_device_token text,
  p_device_name text,
  p_platform text
) returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_workspace public.bd_workspaces;
  v_existing public.bd_account_workspaces;
  v_token_hash text;
begin
  if v_user_id is null then raise exception 'authentication_required'; end if;
  if p_name is null or length(trim(p_name)) not between 1 and 120 then raise exception 'invalid_workspace_name'; end if;
  if length(coalesce(p_device_token, '')) < 40 then raise exception 'invalid_device_credential'; end if;
  if p_device_name is null or length(trim(p_device_name)) not between 1 and 100 then raise exception 'invalid_device_name'; end if;
  if p_platform not in ('android', 'ios', 'macos', 'windows', 'linux', 'web', 'unknown') then raise exception 'invalid_platform'; end if;

  select * into v_existing from public.bd_account_workspaces where user_id = v_user_id;
  if found then
    select * into v_workspace from public.bd_workspaces where id = v_existing.workspace_id;
    return jsonb_build_object('workspace_id', v_workspace.id, 'workspace_name', v_workspace.name);
  end if;

  v_token_hash := public.bd_token_hash(p_device_token);
  if exists (select 1 from public.bd_devices d where d.token_hash = v_token_hash or d.id = p_device_id) then
    raise exception 'device_already_registered';
  end if;
  insert into public.bd_workspaces(name) values (trim(p_name)) returning * into v_workspace;
  insert into public.bd_devices(id, workspace_id, token_hash, name, platform, role)
    values (p_device_id, v_workspace.id, v_token_hash, trim(p_device_name), p_platform, 'owner');
  insert into public.bd_account_workspaces(user_id, workspace_id)
    values (v_user_id, v_workspace.id);
  return jsonb_build_object('workspace_id', v_workspace.id, 'workspace_name', v_workspace.name,
                            'device_id', p_device_id, 'role', 'owner', 'permission', 'edit');
end
$$;

create or replace function public.bd_account_attach_workspace(
  p_workspace_id uuid,
  p_device_id uuid,
  p_device_token text
) returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_device public.bd_devices;
  v_workspace public.bd_workspaces;
  v_existing_workspace_id uuid;
begin
  if v_user_id is null then raise exception 'authentication_required'; end if;
  select * into v_device from public.bd_devices d
   where d.id = p_device_id and d.workspace_id = p_workspace_id
     and d.token_hash = public.bd_token_hash(p_device_token) and d.is_active;
  if not found then raise exception 'device_revoked_or_invalid'; end if;
  if v_device.role <> 'owner' then raise exception 'owner_device_required'; end if;

  select a.workspace_id into v_existing_workspace_id
    from public.bd_account_workspaces a where a.user_id = v_user_id;
  if found then
    if v_existing_workspace_id <> p_workspace_id then raise exception 'account_workspace_already_set'; end if;
    select * into v_workspace from public.bd_workspaces where id = p_workspace_id;
    return jsonb_build_object('workspace_id', v_workspace.id, 'workspace_name', v_workspace.name);
  end if;

  select * into v_workspace from public.bd_workspaces where id = p_workspace_id;
  if not found then raise exception 'workspace_unavailable'; end if;
  insert into public.bd_account_workspaces(user_id, workspace_id)
    values (v_user_id, p_workspace_id);
  return jsonb_build_object('workspace_id', v_workspace.id, 'workspace_name', v_workspace.name);
end
$$;

create or replace function public.bd_account_register_device(
  p_device_id uuid,
  p_device_token text,
  p_device_name text,
  p_platform text
) returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_workspace_id uuid;
  v_workspace public.bd_workspaces;
  v_device public.bd_devices;
  v_token_hash text;
begin
  if v_user_id is null then raise exception 'authentication_required'; end if;
  if length(coalesce(p_device_token, '')) < 40 then raise exception 'invalid_device_credential'; end if;
  if p_device_name is null or length(trim(p_device_name)) not between 1 and 100 then raise exception 'invalid_device_name'; end if;
  if p_platform not in ('android', 'ios', 'macos', 'windows', 'linux', 'web', 'unknown') then raise exception 'invalid_platform'; end if;
  select a.workspace_id into v_workspace_id
    from public.bd_account_workspaces a where a.user_id = v_user_id;
  if not found then raise exception 'account_workspace_not_found'; end if;
  select * into v_workspace from public.bd_workspaces where id = v_workspace_id;
  if not found then raise exception 'workspace_unavailable'; end if;

  v_token_hash := public.bd_token_hash(p_device_token);
  select * into v_device from public.bd_devices d where d.id = p_device_id;
  if found then
    if v_device.workspace_id <> v_workspace_id or v_device.token_hash <> v_token_hash then
      raise exception 'device_identity_conflict';
    end if;
    if not v_device.is_active then raise exception 'device_revoked'; end if;
  else
    if exists (select 1 from public.bd_devices d where d.token_hash = v_token_hash) then
      raise exception 'credential_already_registered';
    end if;
    insert into public.bd_devices(id, workspace_id, token_hash, name, platform, role)
      values (p_device_id, v_workspace_id, v_token_hash, trim(p_device_name), p_platform, 'linked')
      returning * into v_device;
  end if;
  update public.bd_devices set last_seen_at = now() where id = p_device_id;
  return jsonb_build_object('workspace_id', v_workspace.id, 'workspace_name', v_workspace.name,
                            'device_id', p_device_id, 'role', v_device.role,
                            'permission', v_device.permission);
end
$$;

revoke all on function public.bd_account_get_workspace() from public, anon, authenticated;
revoke all on function public.bd_account_create_workspace(text, uuid, text, text, text) from public, anon, authenticated;
revoke all on function public.bd_account_attach_workspace(uuid, uuid, text) from public, anon, authenticated;
revoke all on function public.bd_account_register_device(uuid, text, text, text) from public, anon, authenticated;
grant execute on function public.bd_account_get_workspace() to authenticated;
grant execute on function public.bd_account_create_workspace(text, uuid, text, text, text) to authenticated;
grant execute on function public.bd_account_attach_workspace(uuid, uuid, text) to authenticated;
grant execute on function public.bd_account_register_device(uuid, text, text, text) to authenticated;

-- The legacy stop-sharing action deletes the cloud workspace. Once an account
-- owns that workspace, blocking deletion protects its account-wide cloud data;
-- invited devices can still be revoked individually by the owner.
create or replace function public.bd_stop_sharing(
  p_workspace_id uuid, p_device_id uuid, p_device_token text
) returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare v_device public.bd_devices;
begin
  select * into v_device from public.bd_devices
   where id = p_device_id and workspace_id = p_workspace_id
     and token_hash = public.bd_token_hash(p_device_token) and is_active for update;
  if not found or v_device.role <> 'owner' then raise exception 'owner_device_required'; end if;
  if exists (select 1 from public.bd_account_workspaces a where a.workspace_id = p_workspace_id) then
    raise exception 'account_workspace_cloud_data_protected';
  end if;
  delete from public.bd_workspaces where id = p_workspace_id;
  return jsonb_build_object('ok', true);
end
$$;
revoke all on function public.bd_stop_sharing(uuid, uuid, text) from public;
grant execute on function public.bd_stop_sharing(uuid, uuid, text) to anon, authenticated;
