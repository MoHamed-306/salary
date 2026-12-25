alter table public.app_sessions
  add column if not exists remember_me boolean not null default false;

create or replace function public.company_login(
  p_username text,
  p_password text,
  p_role text,
  p_device_id text,
  p_remember boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = ''
AS $$
declare
  v_company public.companies%rowtype;
  v_password_hash text;
  v_token text;
  v_expires_at timestamptz;
begin
  if p_role not in ('employee', 'manager') then
    return jsonb_build_object('status', 'invalid');
  end if;

  select * into v_company
  from public.companies c
  where (p_role = 'employee' and c.employee_username = p_username)
     or (p_role = 'manager' and c.manager_username = p_username);

  if not found then
    return jsonb_build_object('status', 'invalid');
  end if;
  if not v_company.is_active then
    return jsonb_build_object('status', 'disabled');
  end if;

  v_password_hash := case p_role
    when 'employee' then v_company.employee_password_hash
    else v_company.manager_password_hash
  end;
  if extensions.crypt(p_password, v_password_hash) <> v_password_hash then
    return jsonb_build_object('status', 'invalid');
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_company.id::text || ':' || p_role, 0));
  delete from public.app_sessions
  where company_id = v_company.id and role = p_role and expires_at <= now();

  if exists (
    select 1 from public.app_sessions s
    where s.company_id = v_company.id and s.role = p_role and s.expires_at > now()
  ) then
    return jsonb_build_object('status', 'locked');
  end if;

  v_token := gen_random_uuid()::text || gen_random_uuid()::text;
  v_expires_at := case
    when coalesce(p_remember, false) then now() + interval '100 years'
    else now() + interval '10 minutes'
  end;

  insert into public.app_sessions(
    token_hash, company_id, role, device_id, expires_at, remember_me
  )
  values (
    encode(extensions.digest(convert_to(v_token, 'UTF8'), 'sha256'), 'hex'),
    v_company.id,
    p_role,
    p_device_id,
    v_expires_at,
    coalesce(p_remember, false)
  );

  return jsonb_build_object(
    'status', 'ok',
    'session_token', v_token,
    'role', p_role,
    'company_id', v_company.id,
    'company_name', v_company.name,
    'username', p_username
  );
end;
$$;

create or replace function public.app_session_heartbeat(p_session_token text)
returns boolean
language plpgsql
security definer
set search_path = ''
AS $$
declare
  v_hash text := encode(extensions.digest(convert_to(p_session_token, 'UTF8'), 'sha256'), 'hex');
  v_updated integer;
begin
  update public.app_sessions s set
    expires_at = case
      when s.remember_me then now() + interval '100 years'
      else now() + interval '10 minutes'
    end
  from public.companies c
  where s.company_id = c.id
    and c.is_active
    and s.token_hash = v_hash
    and s.expires_at > now();
  get diagnostics v_updated = row_count;
  if v_updated > 0 then return true; end if;

  update public.superadmin_sessions set expires_at = now() + interval '10 minutes'
  where token_hash = v_hash and expires_at > now();
  get diagnostics v_updated = row_count;
  return v_updated > 0;
end;
$$;

revoke execute on function public.company_login(text, text, text, text, boolean) from public;
revoke execute on function public.app_session_heartbeat(text) from public;
grant execute on function public.company_login(text, text, text, text, boolean) to anon, authenticated;
grant execute on function public.app_session_heartbeat(text) to anon, authenticated;

notify pgrst, 'reload schema';
