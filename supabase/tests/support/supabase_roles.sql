-- Stand-in for what a hosted Supabase project already has: the anon and authenticated roles.
-- Only used by standalone.sh; the Supabase CLI creates these itself.
create role anon nologin;
create role authenticated nologin;
