-- 20/12/2026 · Stock de cajas en el local de cada cliente mayorista.
-- El cliente carga todos los días lo que vendió; Apolonia ve cuánto le queda y para cuántos días le alcanza.
--  * Al marcar un pedido como Entregado, las cajas (productos tipo 'mayorista') se suman al stock del cliente.
--    Si después se cancela, se restan.
--  * El cliente carga la venta de cada día (se puede corregir: se guarda el total del día, no se suma dos veces).
--  * El cliente puede hacer un conteo (stock inicial o corrección).

create table apo_cli_stock (
  cliente_id uuid not null references apo_clientes(user_id) on delete cascade,
  producto_id uuid not null references apo_productos(id) on delete cascade,
  variante text not null default '',
  cantidad numeric(14,3) not null default 0,
  actualizado_en timestamptz not null default now(),
  primary key (cliente_id, producto_id, variante)
);

create table apo_cli_ventas (
  cliente_id uuid not null references apo_clientes(user_id) on delete cascade,
  producto_id uuid not null references apo_productos(id) on delete cascade,
  variante text not null default '',
  fecha date not null,
  cantidad numeric(14,3) not null check (cantidad >= 0),
  cargado_en timestamptz not null default now(),
  primary key (cliente_id, producto_id, variante, fecha)
);
create index on apo_cli_ventas (cliente_id, fecha desc);

create table apo_cli_movimientos (
  id uuid primary key default gen_random_uuid(),
  cliente_id uuid not null references apo_clientes(user_id) on delete cascade,
  producto_id uuid not null references apo_productos(id) on delete cascade,
  variante text not null default '',
  tipo text not null check (tipo in ('recepcion', 'venta', 'conteo', 'anulacion')),
  cantidad numeric(14,3) not null,        -- positivo suma, negativo resta
  stock_final numeric(14,3),
  fecha date,                             -- día de venta (tipo venta)
  pedido_id uuid references apo_pedidos(id) on delete set null,
  creado_por uuid default auth.uid(),
  creado_en timestamptz not null default now()
);
create index on apo_cli_movimientos (cliente_id, creado_en desc);

alter table apo_pedidos add column cli_stock_sumado boolean not null default false;

alter table apo_cli_stock enable row level security;
alter table apo_cli_ventas enable row level security;
alter table apo_cli_movimientos enable row level security;
revoke all on apo_cli_stock, apo_cli_ventas, apo_cli_movimientos from anon, authenticated;

create or replace function public.apo_hoy() returns date
language sql stable set search_path = public as $$ select (now() at time zone 'America/Argentina/Buenos_Aires')::date $$;

-- Suma interna al stock de un cliente
create or replace function public.apo_cli_sumar(p_cli uuid, p_prod uuid, p_var text, p_delta numeric, p_tipo text, p_fecha date, p_pedido uuid)
returns numeric
language plpgsql security definer set search_path = public as $$
declare final numeric;
begin
  insert into apo_cli_stock (cliente_id, producto_id, variante) values (p_cli, p_prod, coalesce(p_var, '')) on conflict do nothing;
  update apo_cli_stock set cantidad = cantidad + p_delta, actualizado_en = now()
  where cliente_id = p_cli and producto_id = p_prod and variante = coalesce(p_var, '') returning cantidad into final;
  if p_delta <> 0 or p_tipo = 'conteo' then
    insert into apo_cli_movimientos (cliente_id, producto_id, variante, tipo, cantidad, stock_final, fecha, pedido_id)
    values (p_cli, p_prod, coalesce(p_var, ''), p_tipo, p_delta, final, p_fecha, p_pedido);
  end if;
  return final;
end $$;
revoke execute on function public.apo_cli_sumar(uuid, uuid, text, numeric, text, date, uuid) from public, anon, authenticated;

-- Pedido entregado → suma las cajas al stock del cliente (una sola vez). Cancelado después → las resta.
create or replace function public.apo_pedido_cli_stock() returns trigger
language plpgsql security definer set search_path = public as $$
declare it record; signo int; tipo_mov text;
begin
  if new.estado = 'entregado' and not old.cli_stock_sumado then
    signo := 1; tipo_mov := 'recepcion'; new.cli_stock_sumado := true;
  elsif new.estado = 'cancelado' and old.cli_stock_sumado then
    signo := -1; tipo_mov := 'anulacion'; new.cli_stock_sumado := false;
  else
    return new;
  end if;
  for it in select i.producto_id, i.variante, sum(i.cantidad) q
            from apo_pedido_items i join apo_productos p on p.id = i.producto_id
            where i.pedido_id = new.id and coalesce(i.tipo, p.tipo) = 'mayorista'
            group by 1, 2 loop
    perform public.apo_cli_sumar(new.cliente_id, it.producto_id, it.variante, signo * it.q, tipo_mov, null, new.id);
  end loop;
  return new;
end $$;
revoke execute on function public.apo_pedido_cli_stock() from public, anon, authenticated;
create trigger apo_pedido_cli_stock before update of estado on apo_pedidos for each row execute function public.apo_pedido_cli_stock();

-- Productos de caja que maneja un cliente (los de su catálogo mayorista, por variante)
create or replace function public.apo_cli_productos(p_cli uuid)
returns table (producto_id uuid, codigo text, nombre text, presentacion text, variante text, orden int)
language sql stable security definer set search_path = public as $$
  select k.id, k.codigo, k.nombre, k.presentacion, v.variante, k.orden
  from public.apo_catalogo_de(p_cli) k
  cross join lateral (select unnest(case when cardinality(k.variantes) > 0 then k.variantes else array[''] end) as variante) v
  where k.tipo = 'mayorista'
  union
  -- también lo que tenga en stock aunque ya no esté en su catálogo
  select p.id, p.codigo, p.nombre, p.presentacion, s.variante, p.orden
  from apo_cli_stock s join apo_productos p on p.id = s.producto_id
  where s.cliente_id = p_cli and s.cantidad <> 0
$$;
revoke execute on function public.apo_cli_productos(uuid) from public, anon, authenticated;

-- Detalle de stock de un cliente (para el cliente y para el admin)
create or replace function public.apo_cli_detalle(p_cli uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  with prods as (select * from public.apo_cli_productos(p_cli)),
       hoy as (select public.apo_hoy() d),
       v14 as (select producto_id, variante, sum(cantidad) q from apo_cli_ventas, hoy
               where cliente_id = p_cli and fecha > hoy.d - 14 and fecha <= hoy.d group by 1, 2),
       dias_cargados as (select count(distinct fecha) n from apo_cli_ventas, hoy where cliente_id = p_cli and fecha > hoy.d - 14 and fecha <= hoy.d)
  select jsonb_build_object(
    'hoy', (select d from hoy),
    'ultima_carga', (select max(fecha) from apo_cli_ventas where cliente_id = p_cli),
    'cargo_hoy', exists (select 1 from apo_cli_ventas, hoy where cliente_id = p_cli and fecha = hoy.d),
    'productos', coalesce((select jsonb_agg(jsonb_build_object(
        'producto_id', p.producto_id, 'codigo', p.codigo, 'nombre', p.nombre, 'presentacion', p.presentacion, 'variante', p.variante,
        'stock', coalesce(s.cantidad, 0),
        'vendido_hoy', (select cantidad from apo_cli_ventas x, hoy where x.cliente_id = p_cli and x.producto_id = p.producto_id and x.variante = p.variante and x.fecha = hoy.d),
        'vendido_ayer', (select cantidad from apo_cli_ventas x, hoy where x.cliente_id = p_cli and x.producto_id = p.producto_id and x.variante = p.variante and x.fecha = hoy.d - 1),
        'vendido_14', coalesce(v.q, 0),
        'prom_dia', round(coalesce(v.q, 0) / greatest((select n from dias_cargados), 1), 2)
      ) order by p.orden, p.codigo, p.variante)
      from prods p
      left join apo_cli_stock s on s.cliente_id = p_cli and s.producto_id = p.producto_id and s.variante = p.variante
      left join v14 v on v.producto_id = p.producto_id and v.variante = p.variante), '[]'::jsonb),
    'dias', coalesce((select jsonb_agg(jsonb_build_object('fecha', f, 'cajas', q) order by f desc) from (
        select fecha f, sum(cantidad) q from apo_cli_ventas, hoy where cliente_id = p_cli and fecha > hoy.d - 14 group by 1) t), '[]'::jsonb),
    'dias_cargados_14', (select n from dias_cargados)
  );
$$;
revoke execute on function public.apo_cli_detalle(uuid) from public, anon, authenticated;

-- Cliente: ¿maneja cajas?
create or replace function public.apo_cli_maneja_cajas() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from apo_clientes where user_id = auth.uid() and estado = 'activo'
                 and (tipo = 'mayorista' or 'mayorista' = any(tipos_extra)));
$$;

create or replace function public.apo_cli_mi_stock() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.apo_cli_maneja_cajas() then raise exception 'Tu cuenta no maneja cajas.'; end if;
  return public.apo_cli_detalle(auth.uid());
end $$;

-- Cliente carga (o corrige) la venta de un día. p_items: [{producto_id, variante, cantidad}]
-- Se guarda el total del día por producto: si vuelve a cargar, se ajusta la diferencia.
create or replace function public.apo_cli_cargar_venta(p_fecha date, p_items jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare cli uuid := auth.uid(); it jsonb; prod uuid; v text; q numeric; antes numeric;
begin
  if not public.apo_cli_maneja_cajas() then raise exception 'Tu cuenta no maneja cajas.'; end if;
  if p_fecha is null or p_fecha > public.apo_hoy() then raise exception 'La fecha no puede ser futura.'; end if;
  if p_fecha < public.apo_hoy() - 7 then raise exception 'Solo se puede cargar o corregir la venta de los últimos 7 días.'; end if;
  for it in select * from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) loop
    prod := (it->>'producto_id')::uuid; v := coalesce(trim(it->>'variante'), ''); q := coalesce((it->>'cantidad')::numeric, 0);
    if q < 0 or q > 100000 then raise exception 'Cantidad inválida.'; end if;
    if not exists (select 1 from public.apo_cli_productos(cli) x where x.producto_id = prod and x.variante = v) then
      raise exception 'Hay un producto que no corresponde a tu cuenta. Actualizá la página.';
    end if;
    select cantidad into antes from apo_cli_ventas where cliente_id = cli and producto_id = prod and variante = v and fecha = p_fecha;
    antes := coalesce(antes, 0);
    if q = 0 then
      delete from apo_cli_ventas where cliente_id = cli and producto_id = prod and variante = v and fecha = p_fecha;
    else
      insert into apo_cli_ventas (cliente_id, producto_id, variante, fecha, cantidad) values (cli, prod, v, p_fecha, q)
      on conflict (cliente_id, producto_id, variante, fecha) do update set cantidad = excluded.cantidad, cargado_en = now();
    end if;
    perform public.apo_cli_sumar(cli, prod, v, -(q - antes), 'venta', p_fecha, null);
  end loop;
  -- Un día "sin ventas" también cuenta como cargado: se marca con un renglón en 0 del primer producto
  if not exists (select 1 from apo_cli_ventas where cliente_id = cli and fecha = p_fecha) then
    select x.producto_id, x.variante into prod, v from public.apo_cli_productos(cli) x order by x.orden limit 1;
    if prod is not null then
      insert into apo_cli_ventas (cliente_id, producto_id, variante, fecha, cantidad) values (cli, prod, v, p_fecha, 0) on conflict do nothing;
    end if;
  end if;
  return public.apo_cli_detalle(cli);
end $$;

-- Cliente cuenta su stock (inicial o corrección). p_items: [{producto_id, variante, cantidad}] = lo que hay
create or replace function public.apo_cli_contar(p_items jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare cli uuid := auth.uid(); it jsonb; prod uuid; v text; q numeric; actual numeric;
begin
  if not public.apo_cli_maneja_cajas() then raise exception 'Tu cuenta no maneja cajas.'; end if;
  for it in select * from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) loop
    prod := (it->>'producto_id')::uuid; v := coalesce(trim(it->>'variante'), ''); q := (it->>'cantidad')::numeric;
    if q is null then continue; end if;
    if q < 0 or q > 100000 then raise exception 'Cantidad inválida.'; end if;
    if not exists (select 1 from public.apo_cli_productos(cli) x where x.producto_id = prod and x.variante = v) then
      raise exception 'Hay un producto que no corresponde a tu cuenta. Actualizá la página.';
    end if;
    select cantidad into actual from apo_cli_stock where cliente_id = cli and producto_id = prod and variante = v;
    perform public.apo_cli_sumar(cli, prod, v, q - coalesce(actual, 0), 'conteo', null, null);
  end loop;
  return public.apo_cli_detalle(cli);
end $$;

-- Admin: resumen de todos los clientes de cajas
create or replace function public.apo_cli_stock_resumen() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.apo_es_admin() then raise exception 'Sin permiso.'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('cliente_id', c.user_id, 'razon_social', c.razon_social, 'direccion', c.direccion)
                     || public.apo_cli_detalle(c.user_id) order by c.razon_social)
    from apo_clientes c
    where c.estado = 'activo' and (c.tipo = 'mayorista' or 'mayorista' = any(c.tipos_extra))
  ), '[]'::jsonb);
end $$;

-- Admin: corrige el stock de un cliente (conteo hecho por Apolonia en el local)
create or replace function public.apo_cli_admin_contar(p_cli uuid, p_prod uuid, p_var text, p_cantidad numeric) returns void
language plpgsql security definer set search_path = public as $$
declare actual numeric;
begin
  if not public.apo_es_admin() then raise exception 'Sin permiso.'; end if;
  if p_cantidad is null or p_cantidad < 0 then raise exception 'Cantidad inválida.'; end if;
  select cantidad into actual from apo_cli_stock where cliente_id = p_cli and producto_id = p_prod and variante = coalesce(p_var, '');
  perform public.apo_cli_sumar(p_cli, p_prod, coalesce(p_var, ''), p_cantidad - coalesce(actual, 0), 'conteo', null, null);
end $$;

revoke execute on function public.apo_cli_maneja_cajas() from public, anon;
revoke execute on function public.apo_cli_mi_stock() from public, anon;
revoke execute on function public.apo_cli_cargar_venta(date, jsonb) from public, anon;
revoke execute on function public.apo_cli_contar(jsonb) from public, anon;
revoke execute on function public.apo_cli_stock_resumen() from public, anon;
revoke execute on function public.apo_cli_admin_contar(uuid, uuid, text, numeric) from public, anon;
grant execute on function public.apo_cli_maneja_cajas() to authenticated;
grant execute on function public.apo_cli_mi_stock() to authenticated;
grant execute on function public.apo_cli_cargar_venta(date, jsonb) to authenticated;
grant execute on function public.apo_cli_contar(jsonb) to authenticated;
grant execute on function public.apo_cli_stock_resumen() to authenticated;
grant execute on function public.apo_cli_admin_contar(uuid, uuid, text, numeric) to authenticated;

-- 23/12 y 26/12/2026 · Aplicadas como "mayoristas_ven_todas_las_cajas" y "restaurantes_ven_todas_las_porciones":
-- en cajas y porciones el precio propio solo reemplaza el precio (el cliente ve todos los productos generales).
-- En pre pizzas se mantiene: con precios propios ve solo esos productos.
