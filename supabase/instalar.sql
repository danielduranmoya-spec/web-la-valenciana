-- =====================================================================
-- La Valenciana · base de datos de la tienda y del panel (Trastienda)
-- Pegar entero en Supabase → SQL Editor → New query → Run.
-- Se puede ejecutar más de una vez sin estropear nada.
-- ANTES de ejecutarlo, cree su usuario en Authentication → Users → Add user:
-- al final del script, todos los usuarios que existan pasan a ser administradores.
-- =====================================================================

-- ---------- TABLAS ----------
create table if not exists categorias (
  id text primary key, nombre text not null, texto text, orden int default 0
);
create table if not exists subcategorias (
  id text primary key, cat text not null references categorias(id) on update cascade,
  nombre text not null, texto text, orden int default 0
);
create table if not exists productos (
  id text primary key,
  cat text not null references categorias(id) on update cascade,
  sub text not null references subcategorias(id) on update cascade,
  nombre text not null,
  precio numeric(10,2) not null check (precio > 0),
  coste numeric(10,2),                       -- solo lo ven los administradores
  icono text, descripcion text,
  variantes jsonb not null default '[]',     -- [{"n":"Rojo","c":"#C0392B"}]
  tipo_var text, medidas jsonb not null default '[]', tipo_medida text,
  por_metro boolean not null default false,
  precios jsonb, etiqueta text, detalles jsonb not null default '[]',
  destacado boolean not null default false, novedad boolean not null default false,
  visible boolean not null default true,
  oferta int check (oferta between 1 and 90),  -- % de rebaja
  uds numeric(10,2) not null default 0,        -- unidades (o metros) en la tienda
  umbral numeric(10,2) not null default 5,     -- a partir de aquí: «Quedan pocas»
  orden int default 0,
  actualizado timestamptz not null default now()
);
create table if not exists pedidos (
  ref text primary key,
  creado timestamptz not null default now(),
  cliente text not null, tel text, email text,
  direccion text, localidad text, cp text,
  entrega text not null check (entrega in ('casa','tienda')),
  canal text not null check (canal in ('tarjeta','whatsapp','correo','tienda')),
  lineas jsonb not null,                      -- [{id,nombre,version,q,precio}]
  subtotal numeric(10,2) not null, envio numeric(10,2) not null default 0,
  descuento numeric(10,2) not null default 0, codigo text,
  total numeric(10,2) not null,
  estado text not null default 'cobrar'
    check (estado in ('cobrar','preparar','enviado','recoger','entregado','cancelado')),
  paypal_id text, notas text, nota_interna text
);
create index if not exists pedidos_creado on pedidos (creado desc);
create table if not exists movimientos (
  id bigint generated always as identity primary key,
  t timestamptz not null default now(),
  producto text references productos(id) on update cascade on delete set null,
  cantidad numeric(10,2) not null, motivo text, quien text
);
create table if not exists ajustes (clave text primary key, valor jsonb);
create table if not exists codigos (
  codigo text primary key, tipo text not null check (tipo in ('%','€')),
  valor numeric(10,2) not null, activo boolean not null default true,
  hasta date, usos int not null default 0
);
create table if not exists registro (
  id bigint generated always as identity primary key,
  t timestamptz not null default now(), quien text, texto text not null
);
create table if not exists admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  nombre text, rol text not null default 'admin' check (rol in ('admin','pedidos','consulta'))
);

-- ---------- ¿QUIÉN ES ADMINISTRADOR? ----------
create or replace function es_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from admins where user_id = auth.uid());
$$;
create or replace function puede_editar() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from admins where user_id = auth.uid() and rol in ('admin','pedidos'));
$$;

-- ---------- PERMISOS (Row Level Security) ----------
-- La tienda (visitantes sin sesión) solo puede LEER el catálogo visible y los ajustes.
-- Los pedidos no se escriben directamente: pasan por la función crear_pedido().
alter table categorias    enable row level security;
alter table subcategorias enable row level security;
alter table productos     enable row level security;
alter table pedidos       enable row level security;
alter table movimientos   enable row level security;
alter table ajustes       enable row level security;
alter table codigos       enable row level security;
alter table registro      enable row level security;
alter table admins        enable row level security;

do $$ declare t text; begin
  foreach t in array array['categorias','subcategorias','productos','pedidos','movimientos','ajustes','codigos','registro'] loop
    execute format('drop policy if exists "admin lee" on %I', t);
    execute format('drop policy if exists "admin escribe" on %I', t);
    execute format('create policy "admin lee" on %I for select to authenticated using (es_admin())', t);
    execute format('create policy "admin escribe" on %I for all to authenticated using (puede_editar()) with check (puede_editar())', t);
  end loop;
end $$;
drop policy if exists "admin ve admins" on admins;
create policy "admin ve admins" on admins for select to authenticated using (es_admin());

drop policy if exists "tienda lee" on categorias;
create policy "tienda lee" on categorias for select to anon using (true);
drop policy if exists "tienda lee" on subcategorias;
create policy "tienda lee" on subcategorias for select to anon using (true);
drop policy if exists "tienda lee" on ajustes;
create policy "tienda lee" on ajustes for select to anon using (true);
drop policy if exists "tienda lee" on productos;
create policy "tienda lee" on productos for select to anon using (visible);
-- El coste es interno: la tienda no puede leer esa columna.
revoke select on productos from anon;
grant select (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,
  precios,etiqueta,detalles,destacado,novedad,visible,oferta,uds,umbral,orden,actualizado) on productos to anon;

-- ---------- FECHA DE ÚLTIMO CAMBIO ----------
create or replace function tocar() returns trigger language plpgsql as $$
begin new.actualizado = now(); return new; end $$;
drop trigger if exists productos_tocar on productos;
create trigger productos_tocar before update on productos for each row execute function tocar();

-- ---------- CREAR PEDIDO (lo llama la tienda) ----------
-- Recalcula precios y envío con los datos de la base (la clienta no puede cambiarlos),
-- comprueba stock, lo descuenta y devuelve la referencia y el total.
create or replace function crear_pedido(datos jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  l jsonb; p productos%rowtype; q numeric; precio numeric;
  sub numeric := 0; env numeric := 0; desc_ numeric := 0; lineas jsonb := '[]';
  r text; aj_envio numeric; aj_gratis numeric; c codigos%rowtype; vac boolean;
begin
  select coalesce((valor)::boolean,false) into vac from ajustes where clave='vacaciones';
  if vac then raise exception 'La tienda está de vacaciones y no admite pedidos ahora mismo.'; end if;
  if coalesce(trim(datos->>'cliente'),'') = '' then raise exception 'Falta el nombre.'; end if;
  if jsonb_array_length(coalesce(datos->'lineas','[]')) = 0 then raise exception 'La cesta está vacía.'; end if;

  for l in select * from jsonb_array_elements(datos->'lineas') loop
    select * into p from productos where id = l->>'id' and visible for update;
    if not found then raise exception 'Un artículo ya no está disponible: %', l->>'id'; end if;
    q := (l->>'q')::numeric;
    if q is null or q <= 0 or q > 50 then raise exception 'Cantidad no válida en %', p.nombre; end if;
    if p.uds < q then raise exception 'No queda bastante de «%» (quedan %).', p.nombre, p.uds; end if;
    precio := coalesce((p.precios->>(l->>'version'))::numeric, p.precio);
    if p.oferta is not null then precio := round(precio * (100 - p.oferta) / 100, 2); end if;
    sub := sub + round(precio * q, 2);
    lineas := lineas || jsonb_build_object('id',p.id,'nombre',p.nombre,'version',l->>'version','q',q,'precio',precio);
    update productos set uds = uds - q where id = p.id;
    insert into movimientos (producto,cantidad,motivo,quien) values (p.id,-q,'Venta web','Tienda');
  end loop;

  if datos->>'codigo' is not null then
    select * into c from codigos where codigo = upper(datos->>'codigo') and activo and (hasta is null or hasta >= current_date);
    if found then
      desc_ := case when c.tipo='%' then round(sub * c.valor / 100, 2) else least(c.valor, sub) end;
      update codigos set usos = usos + 1 where codigo = c.codigo;
    end if;
  end if;

  if datos->>'entrega' = 'casa' then
    select (valor)::numeric into aj_envio from ajustes where clave='envio';
    select (valor)::numeric into aj_gratis from ajustes where clave='envioGratis';
    env := case when sub - desc_ >= coalesce(aj_gratis,50) then 0 else coalesce(aj_envio,4.95) end;
  end if;

  r := 'LV-' || to_char(now() at time zone 'Europe/Madrid','YYMMDD') || '-' || upper(substr(md5(random()::text),1,4));
  insert into pedidos (ref,cliente,tel,email,direccion,localidad,cp,entrega,canal,lineas,subtotal,envio,descuento,codigo,total,paypal_id,notas)
  values (r, datos->>'cliente', datos->>'tel', datos->>'email', datos->>'direccion', datos->>'localidad', datos->>'cp',
          coalesce(datos->>'entrega','tienda'), coalesce(datos->>'canal','whatsapp'), lineas, sub, env, desc_,
          case when desc_>0 then c.codigo end, sub - desc_ + env, datos->>'paypal_id', datos->>'notas');
  return jsonb_build_object('ref', r, 'total', sub - desc_ + env, 'envio', env, 'descuento', desc_);
end $$;
revoke all on function crear_pedido(jsonb) from public;
grant execute on function crear_pedido(jsonb) to anon, authenticated;

-- ---------- CANCELAR PEDIDO (devuelve el stock) ----------
create or replace function cancelar_pedido(pref text) returns void
language plpgsql security definer set search_path = public as $$
declare pe pedidos%rowtype; l jsonb;
begin
  if not puede_editar() then raise exception 'Sin permiso'; end if;
  select * into pe from pedidos where ref = pref for update;
  if not found or pe.estado = 'cancelado' then return; end if;
  for l in select * from jsonb_array_elements(pe.lineas) loop
    update productos set uds = uds + (l->>'q')::numeric where id = l->>'id';
    insert into movimientos (producto,cantidad,motivo,quien) values (l->>'id',(l->>'q')::numeric,'Pedido '||pref||' cancelado',
      (select nombre from admins where user_id = auth.uid()));
  end loop;
  update pedidos set estado = 'cancelado' where ref = pref;
end $$;
revoke all on function cancelar_pedido(text) from public, anon;
grant execute on function cancelar_pedido(text) to authenticated;

-- ---------- PRIMER ADMINISTRADOR ----------
-- Solo si todavía no hay ninguno: los usuarios que ya existan pasan a ser administradores.
-- (Después, el acceso se da desde el panel: Ajustes → Quién puede entrar.)
insert into admins (user_id, nombre, rol)
select id, split_part(email,'@',1), 'admin' from auth.users
where not exists (select 1 from admins)
on conflict (user_id) do nothing;

-- ---------- CATÁLOGO ACTUAL DE LA WEB (no sobrescribe lo que ya exista) ----------
-- Stock inicial provisional: 25 uds. (3 en los que la web marcaba «quedan pocas»). Corríjalo desde el panel.
insert into categorias (id,nombre,texto,orden) values ('merceria','Mercería','Lo que hace falta para coser, arreglar y terminar bien: hilos, agujas, botones, cintas y cremalleras.',0) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('hilos','merceria','Hilos','Para coser a mano y a máquina, bordar y rematar. Si duda con el tono, envíenos una foto de la tela.',0) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('botones','merceria','Botones','De camisa, de abrigo, de madera y para forrar. Le ayudamos a encontrar el que se le ha caído.',1) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('cremalleras','merceria','Cremalleras','Fijas, invisibles, separables y metálicas, en varias medidas.',2) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('cintas','merceria','Cintas y puntillas','Raso, terciopelo, bies y puntillas de algodón. Las de metro se cortan a la medida que pida.',3) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('agujas','merceria','Agujas y alfileres','Agujas de mano y de máquina, alfileres, dedales y enhebradores.',4) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('lanas','merceria','Lanas y labores','Ovillos, agujas de punto, ganchillos y bastidores para tejer y bordar.',5) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('corte','merceria','Tijeras y medición','Tijeras de costura, cintas métricas y lo necesario para marcar y descoser.',6) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('cierres','merceria','Elásticos y cierres','Elásticos por metros, corchetes, broches de presión y velcro.',7) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('apliques','merceria','Parches y apliques','Rodilleras, apliques bordados y entretela para arreglos que duran.',8) on conflict (id) do nothing;
insert into categorias (id,nombre,texto,orden) values ('complementos','Complementos','Medias, calcetines, bolsos y detalles para completar el vestir de cada día y el de fiesta.',1) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('medias','complementos','Medias y pantis','Transparentes, tupidas y de descanso, en todas las tallas.',0) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('calcetines','complementos','Calcetines','De vestir, térmicos, invisibles y sin puño que no aprieta.',1) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('lenceria','complementos','Lencería y ropa interior','Algodón suave, costuras planas y tallas amplias.',2) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('panuelos','complementos','Pañuelos y bufandas','Seda, viscosa y punto para el cuello, el pelo o el bolso.',3) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('bolsos','complementos','Bolsos y monederos','Bolsos de hombro, bandoleras, carteras y el monedero de boquilla de siempre.',4) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('bisuteria','complementos','Bisutería','Perlas, pulseras y broches con cierres fáciles de poner.',5) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('abanicos','complementos','Abanicos','De madera y tela, de encaje para ceremonia, y su funda.',6) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('paraguas','complementos','Paraguas','Plegables automáticos y de bastón grande.',7) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('pelo','complementos','Accesorios para el pelo','Pinzas, diademas, horquillas y coleteros que no tiran.',8) on conflict (id) do nothing;
insert into categorias (id,nombre,texto,orden) values ('capsulas','Cápsulas','Selecciones cerradas y preparadas en una caja: para empezar una labor, para la temporada o para regalar.',2) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('empezar','capsulas','Para empezar','Todo lo necesario para su primera labor, con un patrón sencillo explicado paso a paso.',0) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('temporada','capsulas','De temporada','Lo que más se lleva cuando cambia el tiempo, ya combinado.',1) on conflict (id) do nothing;
insert into subcategorias (id,cat,nombre,texto,orden) values ('regalar','capsulas','Para regalar','Detalles preparados en caja con lazo. Si quiere, le añadimos una tarjeta escrita.',2) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('hilo-coser-100','merceria','hilos','Hilo de coser poliéster 100 m',1.95,'bobina','Hilo resistente para coser a mano y a máquina. Sirve para casi todos los tejidos: algodón, mezcla y sintético.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Negro","c":"#2B2629"},{"n":"Azul marino","c":"#24365C"},{"n":"Rojo","c":"#C0392B"},{"n":"Beige","c":"#D8C3A5"},{"n":"Gris perla","c":"#C9C9CC"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Verde botella","c":"#2F5D45"},{"n":"Burdeos","c":"#7B2335"},{"n":"Mostaza","c":"#D3A238"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["Bobina de 100 metros","100 % poliéster","Para máquina y para coser a mano"]'::jsonb,true,false,25,5,0) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('hilo-coser-500','merceria','hilos','Hilo de coser poliéster 500 m',4.8,'bobina','Bobina grande para quien cose a menudo. Mismo hilo de confianza, más metros y mejor precio.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Negro","c":"#2B2629"},{"n":"Azul marino","c":"#24365C"},{"n":"Gris marengo","c":"#5C5F66"},{"n":"Crudo","c":"#EFE6D2"},{"n":"Beige","c":"#D8C3A5"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["Bobina de 500 metros","100 % poliéster","Ideal para máquina de coser"]'::jsonb,false,false,25,5,1) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('hilo-bordar','merceria','hilos','Madeja de hilo de bordar algodón',1.1,'madeja','Madeja de 6 cabos que se pueden separar. Brillo suave y colores que aguantan el lavado.','[{"n":"Rojo","c":"#C0392B"},{"n":"Celeste","c":"#A8CDEB"},{"n":"Verde menta","c":"#A8D8C0"},{"n":"Amarillo","c":"#F2D45C"},{"n":"Lila","c":"#B9A3D6"},{"n":"Rosa chicle","c":"#EE8FB0"},{"n":"Negro","c":"#2B2629"},{"n":"Blanco","c":"#FFFFFF"},{"n":"Naranja","c":"#E07B39"},{"n":"Turquesa","c":"#3FB5B0"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["8 metros por madeja","100 % algodón mercerizado","Se separa en cabos"]'::jsonb,false,false,25,5,2) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('hilo-invisible','merceria','hilos','Hilo invisible de nailon',2.5,'bobina','Para dobladillos y arreglos que no se deben notar. Se adapta a cualquier color de tela.','[{"n":"Transparente","c":"#EAF2F5"},{"n":"Negro","c":"#2B2629"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["Bobina de 200 metros","Nailon monofilamento"]'::jsonb,false,false,25,5,3) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('hilo-pespunte','merceria','hilos','Hilo grueso para pespunte vaquero',2.95,'bobina','Hilo de grosor extra para costuras vistas en vaqueros, bolsos y tapicería.','[{"n":"Mostaza","c":"#D3A238"},{"n":"Crudo","c":"#EFE6D2"},{"n":"Azul marino","c":"#24365C"},{"n":"Negro","c":"#2B2629"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["Bobina de 30 metros","Grosor 30","Usar con aguja de vaquero"]'::jsonb,false,false,25,5,4) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('hilo-elastico','merceria','hilos','Hilo elástico para fruncir',1.85,'bobina','Para hacer fruncidos y nido de abeja en la canilla de la máquina.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Negro","c":"#2B2629"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["Bobina de 20 metros"]'::jsonb,false,false,25,5,5) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('boton-camisa','merceria','botones','Botones de camisa 4 agujeros (12 ud.)',1.6,'boton','Botón clásico de 11 mm para camisas y blusas. Bolsita de 12 unidades.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Nácar","c":"#F1ECE4"},{"n":"Negro","c":"#2B2629"},{"n":"Celeste","c":"#A8CDEB"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Beige","c":"#D8C3A5"}]'::jsonb,'color','["11 mm","14 mm"]'::jsonb,'medida',false,null,null,'["12 unidades","Diámetro 11 mm","Resina"]'::jsonb,true,false,25,5,6) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('boton-abrigo','merceria','botones','Botón de abrigo con pie (4 ud.)',3.4,'boton-pie','Botón grande con pie para abrigos y chaquetones. Cose sin que la prenda tire.','[{"n":"Negro","c":"#2B2629"},{"n":"Marrón","c":"#6F4A31"},{"n":"Camel","c":"#B98A55"},{"n":"Gris marengo","c":"#5C5F66"},{"n":"Azul marino","c":"#24365C"},{"n":"Carey","c":"#8B5A2B"}]'::jsonb,'color','["20 mm","25 mm","30 mm"]'::jsonb,'medida',false,null,null,'["4 unidades","Diámetro 25 mm"]'::jsonb,false,false,25,5,7) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('boton-madera','merceria','botones','Botones de madera natural (6 ud.)',2.2,'boton','Botón de madera de dos agujeros. Ideal para punto, rebecas y ropa de bebé.','[{"n":"Camel","c":"#B98A55"},{"n":"Marrón","c":"#6F4A31"},{"n":"Beige","c":"#D8C3A5"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["6 unidades","Diámetro 18 mm"]'::jsonb,false,false,25,5,8) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('boton-metal','merceria','botones','Botón metálico con ancla (4 ud.)',3.9,'boton-metal','Botón de aire marinero con relieve. Da un toque elegante a chaquetas y blazers.','[{"n":"Dorado","c":"#C9A54B"},{"n":"Plata","c":"#C3C7CC"},{"n":"Gris marengo","c":"#5C5F66"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["4 unidades","Diámetro 18 mm","Metal con pie"]'::jsonb,false,false,25,5,9) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('boton-infantil','merceria','botones','Botones infantiles de colores (8 ud.)',2.4,'boton-flor','Botones con forma de flor para ropa de niño y manualidades.','[{"n":"Rosa chicle","c":"#EE8FB0"},{"n":"Celeste","c":"#A8CDEB"},{"n":"Amarillo","c":"#F2D45C"},{"n":"Verde menta","c":"#A8D8C0"},{"n":"Lila","c":"#B9A3D6"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["8 unidades","Diámetro 15 mm"]'::jsonb,false,false,25,5,10) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('boton-forrar','merceria','botones','Botones para forrar con tela (5 ud.)',2.75,'boton','Botón metálico con tapa para forrar con la misma tela de la prenda.','[{"n":"Plata","c":"#C3C7CC"}]'::jsonb,'color','["15 mm","19 mm","23 mm"]'::jsonb,'medida',false,null,null,'["5 unidades","Incluye tapas"]'::jsonb,false,false,25,5,11) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('broche-presion','merceria','cierres','Broches de presión para coser (10 ud.)',1.7,'broche','Automáticos de coser para cierres discretos en blusas, vestidos y cojines.','[{"n":"Negro","c":"#2B2629"},{"n":"Plata","c":"#C3C7CC"},{"n":"Transparente","c":"#EAF2F5"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["10 juegos","Varias medidas"]'::jsonb,false,false,25,5,12) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('cremallera-fija','merceria','cremalleras','Cremallera de nailon fija',1.4,'cremallera','Cremallera para faldas, pantalones y cojines. Cerrada por abajo.','[{"n":"Negro","c":"#2B2629"},{"n":"Blanco","c":"#FFFFFF"},{"n":"Azul marino","c":"#24365C"},{"n":"Rojo","c":"#C0392B"},{"n":"Beige","c":"#D8C3A5"},{"n":"Gris perla","c":"#C9C9CC"},{"n":"Burdeos","c":"#7B2335"},{"n":"Verde botella","c":"#2F5D45"},{"n":"Rosa empolvado","c":"#E9B9C3"}]'::jsonb,'color','["15 cm","20 cm","25 cm"]'::jsonb,'medida',false,null,null,'[]'::jsonb,false,false,25,5,13) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('cremallera-invisible','merceria','cremalleras','Cremallera invisible',1.75,'cremallera','Queda oculta en la costura. Perfecta para vestidos y faldas de fiesta.','[{"n":"Negro","c":"#2B2629"},{"n":"Blanco","c":"#FFFFFF"},{"n":"Azul marino","c":"#24365C"},{"n":"Beige","c":"#D8C3A5"},{"n":"Rojo","c":"#C0392B"},{"n":"Rosa empolvado","c":"#E9B9C3"}]'::jsonb,'color','["20 cm","40 cm","55 cm"]'::jsonb,'medida',false,null,null,'[]'::jsonb,false,false,25,5,14) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('cremallera-separable','merceria','cremalleras','Cremallera separable para chaqueta',3.95,'cremallera','Se abre por completo. Para cazadoras, chaquetas de punto y abrigos.','[{"n":"Negro","c":"#2B2629"},{"n":"Azul marino","c":"#24365C"},{"n":"Gris marengo","c":"#5C5F66"},{"n":"Rojo","c":"#C0392B"},{"n":"Marrón","c":"#6F4A31"}]'::jsonb,'color','["50 cm","60 cm","70 cm"]'::jsonb,'medida',false,null,null,'[]'::jsonb,false,false,25,5,15) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('cremallera-metal','merceria','cremalleras','Cremallera metálica vaquera',1.95,'cremallera-metal','Dientes de metal resistentes para vaqueros y prendas de trabajo.','[{"n":"Dorado","c":"#C9A54B"},{"n":"Plata","c":"#C3C7CC"},{"n":"Gris marengo","c":"#5C5F66"}]'::jsonb,'color','["12 cm","18 cm"]'::jsonb,'medida',false,null,null,'[]'::jsonb,false,false,25,5,16) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('tirador','merceria','cremalleras','Tirador de repuesto para cremallera (3 ud.)',1.5,'tirador','Si se ha roto el tirador, no hace falta cambiar toda la cremallera.','[{"n":"Negro","c":"#2B2629"},{"n":"Plata","c":"#C3C7CC"},{"n":"Dorado","c":"#C9A54B"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["3 unidades","Para dientes de 5 mm"]'::jsonb,false,false,25,5,17) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('puntilla-algodon','merceria','cintas','Puntilla de algodón (metro)',1.8,'puntilla','Puntilla tradicional para sábanas, toallas y ropa de bebé. Se vende por metros.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Crudo","c":"#EFE6D2"},{"n":"Beige","c":"#D8C3A5"}]'::jsonb,'color','["2 cm de ancho","4 cm de ancho"]'::jsonb,'medida',true,null,null,'[]'::jsonb,false,false,25,10,18) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('cinta-raso','merceria','cintas','Cinta de raso doble cara (metro)',0.65,'cinta','Brillante por ambos lados. Para lazos, regalos, ramos y arreglos.','[{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Blanco","c":"#FFFFFF"},{"n":"Rojo","c":"#C0392B"},{"n":"Azul marino","c":"#24365C"},{"n":"Celeste","c":"#A8CDEB"},{"n":"Dorado","c":"#C9A54B"},{"n":"Negro","c":"#2B2629"},{"n":"Burdeos","c":"#7B2335"},{"n":"Verde menta","c":"#A8D8C0"},{"n":"Lila","c":"#B9A3D6"}]'::jsonb,'color','["6 mm","10 mm","25 mm"]'::jsonb,'medida',true,null,null,'[]'::jsonb,false,false,25,10,19) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('cinta-terciopelo','merceria','cintas','Cinta de terciopelo (metro)',0.95,'cinta','Tacto suave y aspecto elegante. Muy usada en sombreros, vestidos y adornos de Navidad.','[{"n":"Negro","c":"#2B2629"},{"n":"Burdeos","c":"#7B2335"},{"n":"Verde botella","c":"#2F5D45"},{"n":"Azul marino","c":"#24365C"},{"n":"Rosa empolvado","c":"#E9B9C3"}]'::jsonb,'color','["10 mm","22 mm"]'::jsonb,'medida',true,null,null,'[]'::jsonb,false,false,25,10,20) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('cinta-bies','merceria','cintas','Cinta al bies (rollo 3 m)',1.95,'cinta','Para rematar bordes, delantales y escotes con un acabado limpio.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Negro","c":"#2B2629"},{"n":"Azul marino","c":"#24365C"},{"n":"Rojo","c":"#C0392B"},{"n":"Estampado lunares","c":"lunares"},{"n":"Estampado flores","c":"flores"}]'::jsonb,'color','["18 mm","25 mm"]'::jsonb,'medida',false,null,null,'[]'::jsonb,false,false,25,5,21) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('cinta-mochila','merceria','cintas','Cinta de mochila (metro)',1.2,'cinta','Cinta fuerte de polipropileno para asas de bolsos y mochilas.','[{"n":"Negro","c":"#2B2629"},{"n":"Azul marino","c":"#24365C"},{"n":"Kaki","c":"#8E8A63"},{"n":"Rojo","c":"#C0392B"}]'::jsonb,'color','["25 mm","30 mm"]'::jsonb,'medida',true,null,null,'[]'::jsonb,false,false,25,10,22) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('cordon','merceria','cintas','Cordón de algodón trenzado (metro)',0.85,'cordon','Para capuchas, pantalones de deporte y bolsitas.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Crudo","c":"#EFE6D2"},{"n":"Negro","c":"#2B2629"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Azul marino","c":"#24365C"}]'::jsonb,'color','["3 mm","5 mm"]'::jsonb,'medida',true,null,null,'[]'::jsonb,false,false,25,10,23) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('alfiler-cabeza','merceria','agujas','Alfileres de cabeza de cristal (40 ud.)',3.2,'alfiler','Alfileres con cabeza de cristal que se ve bien y no se derrite con la plancha.','[{"n":"Multicolor","c":"linear"},{"n":"Rosa chicle","c":"#EE8FB0"},{"n":"Celeste","c":"#A8CDEB"},{"n":"Blanco","c":"#FFFFFF"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["40 unidades","Largo 38 mm","Cabeza de cristal"]'::jsonb,false,false,25,5,24) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('alfiler-perla','merceria','agujas','Alfileres de cabeza de perla (100 ud.)',2.6,'alfiler','Cabeza redonda grande, fáciles de coger. Muy cómodos si cuesta ver o sujetar.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Nácar","c":"#F1ECE4"},{"n":"Multicolor","c":"linear"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["100 unidades","Largo 36 mm"]'::jsonb,false,false,25,5,25) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('imperdibles','merceria','agujas','Imperdibles surtidos (30 ud.)',1.5,'imperdible','Tres tamaños en un estuche. Siempre vienen bien a mano.','[{"n":"Plata","c":"#C3C7CC"},{"n":"Dorado","c":"#C9A54B"},{"n":"Negro","c":"#2B2629"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["30 unidades","3 tamaños"]'::jsonb,false,false,25,5,26) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('agujas-mano','merceria','agujas','Agujas de coser a mano surtidas (20 ud.)',1.95,'aguja','Estuche con agujas finas, medianas y de zurcir. Ojo amplio para enhebrar mejor.','[{"n":"Surtido","c":null}]'::jsonb,null,'[]'::jsonb,null,false,null,null,'["20 unidades","Varios tamaños"]'::jsonb,false,false,25,5,27) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('agujas-maquina','merceria','agujas','Agujas para máquina de coser (5 ud.)',3.5,'aguja','Agujas de máquina doméstica. Cambie la aguja cada pocas horas de costura para que el punto salga bien.','[{"n":"Nº 70 · tejido fino","c":null},{"n":"Nº 80 · universal","c":null},{"n":"Nº 90 · universal","c":null},{"n":"Nº 100 · vaquero","c":null},{"n":"Punta bola · punto","c":null}]'::jsonb,'tipo','[]'::jsonb,null,false,null,null,'["5 unidades","Para máquina doméstica"]'::jsonb,false,false,25,5,28) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('enhebrador','merceria','agujas','Enhebrador de agujas (3 ud.)',1.2,'enhebrador','Pasa el hilo por el ojo de la aguja sin esfuerzo. Muy recomendado si cuesta ver de cerca.','[{"n":"Plata","c":"#C3C7CC"},{"n":"Rosa chicle","c":"#EE8FB0"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["3 unidades"]'::jsonb,false,false,25,5,29) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('dedal','merceria','agujas','Dedal metálico',1.8,'dedal','Dedal clásico para proteger el dedo al coser a mano.','[{"n":"Talla S","c":null},{"n":"Talla M","c":null},{"n":"Talla L","c":null}]'::jsonb,'talla','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,30) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('acerico','merceria','agujas','Acerico de pulsera',4.5,'acerico','Alfiletero con pulsera para tener los alfileres siempre a mano mientras cose.','[{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Estampado flores","c":"flores"},{"n":"Verde menta","c":"#A8D8C0"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,31) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('ovillo-acrilico','merceria','lanas','Ovillo de lana acrílica 100 g',2.95,'ovillo','Suave, lavable a máquina y que no pica. Rinde mucho para mantas, bufandas y jerséis.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Crudo","c":"#EFE6D2"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Celeste","c":"#A8CDEB"},{"n":"Gris perla","c":"#C9C9CC"},{"n":"Mostaza","c":"#D3A238"},{"n":"Burdeos","c":"#7B2335"},{"n":"Azul marino","c":"#24365C"},{"n":"Verde botella","c":"#2F5D45"},{"n":"Lila","c":"#B9A3D6"},{"n":"Negro","c":"#2B2629"},{"n":"Coral","c":"#EE7F6A"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["100 g, unos 280 m","100 % acrílico","Aguja recomendada 4-4,5 mm"]'::jsonb,true,false,25,5,32) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('ovillo-bebe','merceria','lanas','Lana de bebé antialérgica 50 g',3.4,'ovillo','Hilado muy fino y suave para patucos, chaquetitas y mantas de bebé.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Celeste","c":"#A8CDEB"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Amarillo","c":"#F2D45C"},{"n":"Verde menta","c":"#A8D8C0"},{"n":"Crudo","c":"#EFE6D2"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["50 g","Aguja recomendada 3 mm"]'::jsonb,false,true,25,5,33) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('happy-cotton','merceria','lanas','Happy Cotton DMC 20 g',1.75,'ovillo','Ovillo de algodón 100 % de DMC, suave y con brillo, en 49 colores. Ideal para amigurumis, ganchillo y pequeñas labores de punto.','[{"n":"750 Beach Hut","c":"#69898D","foto":"assets/tienda/fotos/happy-cotton/750.webp"},{"n":"751 Tea Time","c":"#B8C2ED","foto":"assets/tienda/fotos/happy-cotton/751.webp"},{"n":"752 Zesty","c":"#D8CB2D","foto":"assets/tienda/fotos/happy-cotton/752.webp"},{"n":"753 Freckle","c":"#FC7D57","foto":"assets/tienda/fotos/happy-cotton/753.webp"},{"n":"754 Cherryade","c":"#CF1441","foto":"assets/tienda/fotos/happy-cotton/754.webp"},{"n":"755 Jammy","c":"#DA185B","foto":"assets/tienda/fotos/happy-cotton/755.webp"},{"n":"756 Currant Bun","c":"#5D2350","foto":"assets/tienda/fotos/happy-cotton/756.webp"},{"n":"757 Moonbeam","c":"#CCC4C3","foto":"assets/tienda/fotos/happy-cotton/757.webp"},{"n":"758 School Days","c":"#192850","foto":"assets/tienda/fotos/happy-cotton/758.webp"},{"n":"759 Pebble","c":"#C0B0AD","foto":"assets/tienda/fotos/happy-cotton/759.webp"},{"n":"760 Flamingo","c":"#EFB8C7","foto":"assets/tienda/fotos/happy-cotton/760.webp"},{"n":"761 Dolly","c":"#F7F5F2","foto":"assets/tienda/fotos/happy-cotton/761.webp"},{"n":"763 Puff","c":"#F9DEE4","foto":"assets/tienda/fotos/happy-cotton/763.webp"},{"n":"764 Piggy","c":"#FCBBC6","foto":"assets/tienda/fotos/happy-cotton/764.webp"},{"n":"765 Bath Time","c":"#E9EDEC","foto":"assets/tienda/fotos/happy-cotton/765.webp"},{"n":"766 Frilly","c":"#FCE4F2","foto":"assets/tienda/fotos/happy-cotton/766.webp"},{"n":"767 Splash","c":"#95AAB1","foto":"assets/tienda/fotos/happy-cotton/767.webp"},{"n":"768 Sulk","c":"#C6939B","foto":"assets/tienda/fotos/happy-cotton/768.webp"},{"n":"769 Unicorn","c":"#E5B5CB","foto":"assets/tienda/fotos/happy-cotton/769.webp"},{"n":"771 Buttercup","c":"#EFD45E","foto":"assets/tienda/fotos/happy-cotton/771.webp"},{"n":"772 Safari","c":"#D0AB73","foto":"assets/tienda/fotos/happy-cotton/772.webp"},{"n":"775 Liquorice","c":"#1E1D22","foto":"assets/tienda/fotos/happy-cotton/775.webp"},{"n":"776 Biscuit","c":"#AC8354","foto":"assets/tienda/fotos/happy-cotton/776.webp"},{"n":"777 Cookie","c":"#664432","foto":"assets/tienda/fotos/happy-cotton/777.webp"},{"n":"778 Sherbet","c":"#D5D791","foto":"assets/tienda/fotos/happy-cotton/778.webp"},{"n":"779 Fizz","c":"#BAE06A","foto":"assets/tienda/fotos/happy-cotton/779.webp"},{"n":"780 Treetop","c":"#5C9149","foto":"assets/tienda/fotos/happy-cotton/780.webp"},{"n":"781 Wicket","c":"#089B59","foto":"assets/tienda/fotos/happy-cotton/781.webp"},{"n":"782 Laundry","c":"#75CB93","foto":"assets/tienda/fotos/happy-cotton/782.webp"},{"n":"784 Seaside","c":"#3CBEBE","foto":"assets/tienda/fotos/happy-cotton/784.webp"},{"n":"785 Bubbly","c":"#8EDBF3","foto":"assets/tienda/fotos/happy-cotton/785.webp"},{"n":"786 Yarch","c":"#0B8DB3","foto":"assets/tienda/fotos/happy-cotton/786.webp"},{"n":"787 Sunday","c":"#EDD98B","foto":"assets/tienda/fotos/happy-cotton/787.webp"},{"n":"788 Quack","c":"#F6E503","foto":"assets/tienda/fotos/happy-cotton/788.webp"},{"n":"789 Lippy","c":"#CB0420","foto":"assets/tienda/fotos/happy-cotton/789.webp"},{"n":"790 Ketchup","c":"#D8553A","foto":"assets/tienda/fotos/happy-cotton/790.webp"},{"n":"791 Chilli","c":"#871D2A","foto":"assets/tienda/fotos/happy-cotton/791.webp"},{"n":"792 Juicy","c":"#F69404","foto":"assets/tienda/fotos/happy-cotton/792.webp"},{"n":"793 Sorbet","c":"#FD8F6F","foto":"assets/tienda/fotos/happy-cotton/793.webp"},{"n":"794 Melon","c":"#F1AC10","foto":"assets/tienda/fotos/happy-cotton/794.webp"},{"n":"795 Giggle","c":"#C65C9D","foto":"assets/tienda/fotos/happy-cotton/795.webp"},{"n":"796 Angel","c":"#C1C8DA","foto":"assets/tienda/fotos/happy-cotton/796.webp"},{"n":"797 Bunting","c":"#7A87C7","foto":"assets/tienda/fotos/happy-cotton/797.webp"},{"n":"798 Princess","c":"#3A4A89","foto":"assets/tienda/fotos/happy-cotton/798.webp"},{"n":"799 Bubblegum","c":"#FA7199","foto":"assets/tienda/fotos/happy-cotton/799.webp"},{"n":"801 Slipper","c":"#FDD3C6","foto":"assets/tienda/fotos/happy-cotton/801.webp"},{"n":"802 Peachy","c":"#F9B594","foto":"assets/tienda/fotos/happy-cotton/802.webp"},{"n":"804 Cinnabun","c":"#BF7B69","foto":"assets/tienda/fotos/happy-cotton/804.webp"},{"n":"805 Treacle","c":"#74301F","foto":"assets/tienda/fotos/happy-cotton/805.webp"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["20 g, unos 43 m","100 % algodón","Ganchillo o agujas de 3 mm"]'::jsonb,false,true,100,10,34) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('agujas-punto','merceria','lanas','Agujas de punto de bambú (par)',4.95,'agujas-punto','Ligeras y cálidas al tacto, no resbalan los puntos.','[{"n":"3 mm","c":null},{"n":"3,5 mm","c":null},{"n":"4 mm","c":null},{"n":"4,5 mm","c":null},{"n":"5 mm","c":null},{"n":"6 mm","c":null},{"n":"8 mm","c":null}]'::jsonb,'medida','[]'::jsonb,null,false,null,null,'["Par de agujas","Largo 35 cm"]'::jsonb,false,false,25,5,35) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('ganchillo','merceria','lanas','Aguja de ganchillo con mango blando',3.6,'ganchillo','Mango ergonómico que cansa menos la mano. Recomendado si se teje mucho rato.','[{"n":"2 mm","c":null},{"n":"2,5 mm","c":null},{"n":"3 mm","c":null},{"n":"3,5 mm","c":null},{"n":"4 mm","c":null},{"n":"5 mm","c":null},{"n":"6 mm","c":null}]'::jsonb,'medida','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,true,25,5,36) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('bastidor','merceria','lanas','Bastidor de bordar de madera',3.25,'bastidor','Mantiene la tela tensa para bordar con comodidad.','[{"n":"15 cm","c":null},{"n":"20 cm","c":null},{"n":"25 cm","c":null}]'::jsonb,'medida','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,37) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('marcadores','merceria','lanas','Marcadores de puntos (20 ud.)',2.1,'marcador','Anillas para señalar vueltas y aumentos en punto y ganchillo.','[{"n":"Multicolor","c":"linear"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,38) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('tijera-costura','merceria','corte','Tijeras de costura 21 cm',12.9,'tijera','Hoja de acero afilada para cortar tela con precisión. Mango cómodo.','[{"n":"Negro","c":"#2B2629"},{"n":"Rosa empolvado","c":"#E9B9C3"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["21 cm","Acero inoxidable"]'::jsonb,false,false,3,5,39) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('tijera-hilo','merceria','corte','Tijera corta-hilos',3.95,'tijera','Pequeña y práctica para cortar hilos junto a la máquina.','[{"n":"Plata","c":"#C3C7CC"},{"n":"Dorado","c":"#C9A54B"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,40) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('cinta-metrica','merceria','corte','Cinta métrica 150 cm',1.6,'metro','Cinta de modista con números grandes por las dos caras.','[{"n":"Amarillo","c":"#F2D45C"},{"n":"Rosa chicle","c":"#EE8FB0"},{"n":"Blanco","c":"#FFFFFF"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["150 cm","Números grandes"]'::jsonb,false,false,25,5,41) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('jaboncillo','merceria','corte','Jaboncillo de sastre (2 ud.)',1.4,'jaboncillo','Marca la tela y se borra al cepillar o lavar.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Celeste","c":"#A8CDEB"},{"n":"Rojo","c":"#C0392B"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,42) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('descosedor','merceria','corte','Descosedor con capuchón',1.75,'descosedor','Para deshacer costuras sin estropear la tela.','[{"n":"Rosa chicle","c":"#EE8FB0"},{"n":"Celeste","c":"#A8CDEB"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,43) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('elastico-plano','merceria','cierres','Elástico plano (metro)',0.7,'elastico','Para cinturillas de faldas y pantalones. Se vende por metros.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Negro","c":"#2B2629"}]'::jsonb,'color','["10 mm","20 mm","30 mm"]'::jsonb,'medida',true,null,null,'[]'::jsonb,false,false,25,10,44) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('elastico-redondo','merceria','cierres','Goma redonda (metro)',0.45,'elastico','Goma fina de sección redonda para mascarillas, puños y manualidades.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Negro","c":"#2B2629"},{"n":"Plata","c":"#C3C7CC"}]'::jsonb,'color','[]'::jsonb,null,true,null,null,'[]'::jsonb,false,false,25,10,45) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('corchetes','merceria','cierres','Corchetes de coser (12 juegos)',1.3,'corchete','Macho y hembra para cierres de faldas y sujetadores.','[{"n":"Negro","c":"#2B2629"},{"n":"Plata","c":"#C3C7CC"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,46) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('velcro','merceria','cierres','Cinta de velcro para coser (metro)',1.9,'velcro','Cierre rápido y fácil. Muy útil para ropa adaptada.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Negro","c":"#2B2629"},{"n":"Beige","c":"#D8C3A5"}]'::jsonb,'color','["20 mm","25 mm"]'::jsonb,'medida',true,null,null,'[]'::jsonb,false,false,25,10,47) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('parche-rodilla','merceria','apliques','Rodilleras termoadhesivas (2 ud.)',2.95,'parche','Se pegan con la plancha. Para reparar pantalones de niño y de trabajo.','[{"n":"Azul marino","c":"#24365C"},{"n":"Negro","c":"#2B2629"},{"n":"Gris marengo","c":"#5C5F66"},{"n":"Azulón","c":"#2C6E9B"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["Par","Termoadhesivas"]'::jsonb,false,false,25,5,48) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('aplique-flor','merceria','apliques','Aplique bordado de flor',1.95,'aplique','Flor bordada para tapar un roto o decorar una prenda. Se pega o se cose.','[{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Rojo","c":"#C0392B"},{"n":"Amarillo","c":"#F2D45C"},{"n":"Celeste","c":"#A8CDEB"},{"n":"Lila","c":"#B9A3D6"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,49) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('entretela','merceria','apliques','Entretela termoadhesiva (metro)',3.4,'tela','Da cuerpo a cuellos, puños y tapetas. Se fija con la plancha.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Negro","c":"#2B2629"}]'::jsonb,'color','[]'::jsonb,null,true,null,null,'[]'::jsonb,false,false,25,10,50) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('kit-costurero','capsulas','empezar','Cápsula Costurero básico',9.95,'costurero','Estuche con hilos, agujas, botones, imperdibles, enhebrador y tijera. Un regalo práctico.','[{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Azul marino","c":"#24365C"},{"n":"Estampado flores","c":"flores"}]'::jsonb,'color','[]'::jsonb,null,false,null,'Para regalar','["Más de 40 piezas","Estuche con cremallera"]'::jsonb,true,false,25,5,51) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('kit-iniciacion-punto','capsulas','empezar','Cápsula Primer punto',19.9,'kit','Dos ovillos, agujas de bambú, marcadores y una hoja con un patrón sencillo de bufanda.','[{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Gris perla","c":"#C9C9CC"},{"n":"Celeste","c":"#A8CDEB"}]'::jsonb,'color','[]'::jsonb,null,false,null,'Para empezar','[]'::jsonb,false,true,25,5,52) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('kit-bordado','capsulas','empezar','Cápsula Punto de cruz',16.5,'kit','Tela marcada, bastidor, seis madejas y aguja. Explicado paso a paso.','[{"n":"Estampado flores","c":"flores"},{"n":"Lila","c":"#B9A3D6"}]'::jsonb,'color','[]'::jsonb,null,false,null,'Para empezar','[]'::jsonb,false,false,25,5,53) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('vale-regalo','capsulas','regalar','Tarjeta regalo La Valenciana',20,'vale','Para canjear en la tienda o en la web. La preparamos en sobre para regalar.','[{"n":"20 €","c":null},{"n":"30 €","c":null},{"n":"50 €","c":null}]'::jsonb,'importe','[]'::jsonb,null,false,'{"20 €":20,"30 €":30,"50 €":50}'::jsonb,null,'[]'::jsonb,false,false,25,5,54) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('panti-20','complementos','medias','Panti transparente 20 den',3.95,'media','Panti fino de uso diario, con braguita reforzada y cintura cómoda.','[{"n":"Carne","c":"#E6C3A6"},{"n":"Visón","c":"#A89080"},{"n":"Negro","c":"#2B2629"},{"n":"Gris marengo","c":"#5C5F66"},{"n":"Azul marino","c":"#24365C"}]'::jsonb,'color','["P","M","G","XG"]'::jsonb,'talla',false,null,null,'["20 deniers","Cintura ancha"]'::jsonb,false,false,25,5,55) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('panti-tupido','complementos','medias','Panti tupido opaco 60 den',5.9,'media','Abriga en invierno y no transparenta. Mantiene el color lavado tras lavado.','[{"n":"Negro","c":"#2B2629"},{"n":"Azul marino","c":"#24365C"},{"n":"Gris marengo","c":"#5C5F66"},{"n":"Marrón","c":"#6F4A31"},{"n":"Burdeos","c":"#7B2335"}]'::jsonb,'color','["P","M","G","XG"]'::jsonb,'talla',false,null,null,'[]'::jsonb,false,true,25,5,56) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('panti-descanso','complementos','medias','Panti de descanso compresión suave',9.95,'media','Compresión ligera que alivia las piernas cansadas. Muy pedido para el día a día.','[{"n":"Carne","c":"#E6C3A6"},{"n":"Visón","c":"#A89080"},{"n":"Negro","c":"#2B2629"}]'::jsonb,'color','["P","M","G","XG"]'::jsonb,'talla',false,null,'Muy pedido','[]'::jsonb,true,false,25,5,57) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('media-liga','complementos','medias','Media con blonda autoadherente',7.5,'media','Media de fiesta con blonda de silicona que se sujeta sola.','[{"n":"Negro","c":"#2B2629"},{"n":"Carne","c":"#E6C3A6"}]'::jsonb,'color','["P-M","G-XG"]'::jsonb,'talla',false,null,null,'[]'::jsonb,false,false,25,5,58) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('calcetin-ejecutivo','complementos','calcetines','Calcetín de caballero hilo de Escocia',4.5,'calcetin','Fino, fresco y resistente. El clásico de vestir.','[{"n":"Negro","c":"#2B2629"},{"n":"Azul marino","c":"#24365C"},{"n":"Gris marengo","c":"#5C5F66"},{"n":"Marrón","c":"#6F4A31"},{"n":"Burdeos","c":"#7B2335"}]'::jsonb,'color','["39-42","43-46"]'::jsonb,'talla',false,null,null,'[]'::jsonb,false,false,25,5,59) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('calcetin-diabetico','complementos','calcetines','Calcetín sin puño que no aprieta',5.5,'calcetin','Sin goma en el puño para no marcar ni dificultar la circulación. Recomendado para pies sensibles y personas con diabetes.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Negro","c":"#2B2629"},{"n":"Gris perla","c":"#C9C9CC"},{"n":"Azul marino","c":"#24365C"}]'::jsonb,'color','["35-38","39-42","43-46"]'::jsonb,'talla',false,null,'Sin presión','[]'::jsonb,true,false,25,5,60) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('calcetin-termico','complementos','calcetines','Calcetín térmico de invierno',6.2,'calcetin','Interior afelpado que mantiene los pies calientes.','[{"n":"Gris perla","c":"#C9C9CC"},{"n":"Burdeos","c":"#7B2335"},{"n":"Azul marino","c":"#24365C"},{"n":"Rosa empolvado","c":"#E9B9C3"}]'::jsonb,'color','["35-38","39-42","43-46"]'::jsonb,'talla',false,null,null,'[]'::jsonb,false,true,25,5,61) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('pinkies','complementos','calcetines','Pinkies invisibles (3 pares)',3.95,'calcetin','No se ven con bailarinas ni zapato bajo. Antideslizante en el talón.','[{"n":"Carne","c":"#E6C3A6"},{"n":"Negro","c":"#2B2629"},{"n":"Blanco","c":"#FFFFFF"}]'::jsonb,'color','["35-38","39-42"]'::jsonb,'talla',false,null,null,'[]'::jsonb,false,false,25,5,62) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('camiseta-interior','complementos','lenceria','Camiseta interior de algodón tirante ancho',8.9,'camiseta','Algodón suave que transpira. Puntilla discreta en el escote.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Carne","c":"#E6C3A6"},{"n":"Negro","c":"#2B2629"}]'::jsonb,'color','["S","M","L","XL","XXL"]'::jsonb,'talla',false,null,null,'[]'::jsonb,false,false,25,5,63) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('braga-algodon','complementos','lenceria','Braga alta de algodón (2 ud.)',9.5,'braga','Cintura alta, costuras planas y tejido sin picores.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Carne","c":"#E6C3A6"},{"n":"Negro","c":"#2B2629"}]'::jsonb,'color','["S","M","L","XL","XXL"]'::jsonb,'talla',false,null,null,'[]'::jsonb,false,false,25,5,64) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('sujetador-sin-aros','complementos','lenceria','Sujetador sin aros de algodón',17.9,'sujetador','Sujeción cómoda, tirantes anchos y cierre delantero, más fácil de abrochar.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Carne","c":"#E6C3A6"},{"n":"Negro","c":"#2B2629"}]'::jsonb,'color','["90","95","100","105","110"]'::jsonb,'talla',false,null,null,'[]'::jsonb,false,false,25,5,65) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('camison','complementos','lenceria','Camisón de algodón manga corta',22.5,'camison','Fresco, amplio y con botones en el escote.','[{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Celeste","c":"#A8CDEB"},{"n":"Estampado flores","c":"flores"}]'::jsonb,'color','["M","L","XL","XXL"]'::jsonb,'talla',false,null,null,'[]'::jsonb,false,false,3,5,66) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('panuelo-seda','complementos','panuelos','Pañuelo de seda estampado',18.9,'panuelo','Pañuelo cuadrado de 90 × 90 cm. Para el cuello, el pelo o el asa del bolso.','[{"n":"Estampado flores","c":"flores"},{"n":"Azul marino","c":"#24365C"},{"n":"Burdeos","c":"#7B2335"},{"n":"Verde botella","c":"#2F5D45"},{"n":"Rosa empolvado","c":"#E9B9C3"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,67) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('fular','complementos','panuelos','Fular de viscosa ligero',12.5,'fular','Suave y amplio, abriga sin pesar. Ideal para entretiempo.','[{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Gris perla","c":"#C9C9CC"},{"n":"Mostaza","c":"#D3A238"},{"n":"Celeste","c":"#A8CDEB"},{"n":"Estampado flores","c":"flores"},{"n":"Kaki","c":"#8E8A63"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,true,25,5,68) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('bufanda-punto','complementos','panuelos','Bufanda de punto suave',14.9,'bufanda','Punto grueso y esponjoso. No pica.','[{"n":"Gris perla","c":"#C9C9CC"},{"n":"Burdeos","c":"#7B2335"},{"n":"Camel","c":"#B98A55"},{"n":"Azul marino","c":"#24365C"},{"n":"Rosa empolvado","c":"#E9B9C3"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,true,25,5,69) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('panuelo-bolsillo','complementos','panuelos','Pañuelos de bolsillo de algodón (3 ud.)',6.5,'panuelito','Pañuelos de tela de los de siempre, en caja para regalar.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Estampado flores","c":"flores"},{"n":"Celeste","c":"#A8CDEB"}]'::jsonb,'color','[]'::jsonb,null,false,null,'Para regalar','[]'::jsonb,false,false,25,5,70) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('bolso-hombro','complementos','bolsos','Bolso de hombro de piel sintética',34.9,'bolso','Tamaño mediano, varios bolsillos y cierre de cremallera. Asa ajustable.','[{"n":"Negro","c":"#2B2629"},{"n":"Camel","c":"#B98A55"},{"n":"Marrón","c":"#6F4A31"},{"n":"Burdeos","c":"#7B2335"},{"n":"Gris marengo","c":"#5C5F66"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,3,5,71) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('bandolera','complementos','bolsos','Bandolera pequeña',24.9,'bandolera','Lo justo, con las manos libres. Correa larga regulable.','[{"n":"Negro","c":"#2B2629"},{"n":"Camel","c":"#B98A55"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Azul marino","c":"#24365C"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,72) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('monedero','complementos','bolsos','Monedero de boquilla',9.9,'monedero','El monedero de toda la vida, con cierre de boquilla que se abre con facilidad.','[{"n":"Negro","c":"#2B2629"},{"n":"Burdeos","c":"#7B2335"},{"n":"Estampado flores","c":"flores"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Azul marino","c":"#24365C"}]'::jsonb,'color','[]'::jsonb,null,false,null,'Muy pedido','[]'::jsonb,true,false,25,5,73) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('cartera','complementos','bolsos','Cartera de señora con tarjetero',19.9,'cartera','Cartera con monedero, ocho tarjetas y departamento para billetes.','[{"n":"Negro","c":"#2B2629"},{"n":"Camel","c":"#B98A55"},{"n":"Burdeos","c":"#7B2335"},{"n":"Rosa empolvado","c":"#E9B9C3"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,74) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('bolsa-compra','complementos','bolsos','Bolsa de la compra plegable',7.95,'bolsa','Se pliega en una bolsita y aguanta hasta 15 kg.','[{"n":"Estampado flores","c":"flores"},{"n":"Estampado lunares","c":"lunares"},{"n":"Azul marino","c":"#24365C"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,75) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('pendientes-perla','complementos','bisuteria','Pendientes de perla de presión',8.9,'pendiente','Perla sintética con cierre de presión fácil de poner.','[{"n":"Nácar","c":"#F1ECE4"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Gris perla","c":"#C9C9CC"}]'::jsonb,'color','["6 mm","8 mm","10 mm"]'::jsonb,'medida',false,null,null,'[]'::jsonb,false,false,25,5,76) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('collar-perlas','complementos','bisuteria','Collar de perlas sintéticas',16.9,'collar','Una vuelta, cierre de imán sencillo de abrochar.','[{"n":"Nácar","c":"#F1ECE4"},{"n":"Gris perla","c":"#C9C9CC"},{"n":"Rosa empolvado","c":"#E9B9C3"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,77) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('pulsera','complementos','bisuteria','Pulsera elástica de cuentas',7.5,'pulsera','Se pone sin cierre. Combina con todo.','[{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Turquesa","c":"#3FB5B0"},{"n":"Dorado","c":"#C9A54B"},{"n":"Plata","c":"#C3C7CC"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,78) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('broche-flor','complementos','bisuteria','Broche de flor para solapa',9.5,'broche-flor','Un detalle para chaquetas, abrigos y pañuelos.','[{"n":"Dorado","c":"#C9A54B"},{"n":"Plata","c":"#C3C7CC"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Burdeos","c":"#7B2335"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,79) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('abanico-madera','complementos','abanicos','Abanico de madera y tela',9.9,'abanico','Abanico clásico de 23 cm con varillaje de madera.','[{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Negro","c":"#2B2629"},{"n":"Celeste","c":"#A8CDEB"},{"n":"Estampado flores","c":"flores"},{"n":"Rojo","c":"#C0392B"},{"n":"Lila","c":"#B9A3D6"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,true,false,25,5,80) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('abanico-encaje','complementos','abanicos','Abanico de encaje para ceremonia',19.5,'abanico','Tela con encaje fino. Ideal para bodas, comuniones y bautizos.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Negro","c":"#2B2629"},{"n":"Crudo","c":"#EFE6D2"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,81) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('funda-abanico','complementos','abanicos','Funda para abanico',4.5,'funda','Protege las varillas dentro del bolso.','[{"n":"Negro","c":"#2B2629"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Estampado flores","c":"flores"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,82) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('paraguas-plegable','complementos','paraguas','Paraguas plegable automático',14.9,'paraguas','Se abre y se cierra con un botón. Cabe en el bolso.','[{"n":"Negro","c":"#2B2629"},{"n":"Azul marino","c":"#24365C"},{"n":"Burdeos","c":"#7B2335"},{"n":"Estampado lunares","c":"lunares"},{"n":"Estampado flores","c":"flores"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,true,25,5,83) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('paraguas-baston','complementos','paraguas','Paraguas de bastón grande',19.9,'paraguas','Puño curvo de madera que sirve de apoyo y cubre a dos personas.','[{"n":"Negro","c":"#2B2629"},{"n":"Azul marino","c":"#24365C"},{"n":"Verde botella","c":"#2F5D45"}]'::jsonb,'color','[]'::jsonb,null,false,null,'Muy resistente','[]'::jsonb,false,false,25,5,84) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('pinza-pelo','complementos','pelo','Pinza de pelo de carey',4.95,'pinza','Pinza tipo garra que sujeta el moño sin tirones.','[{"n":"Carey","c":"#8B5A2B"},{"n":"Negro","c":"#2B2629"},{"n":"Nácar","c":"#F1ECE4"},{"n":"Rosa empolvado","c":"#E9B9C3"}]'::jsonb,'color','["Pequeña","Mediana","Grande"]'::jsonb,'medida',false,null,null,'[]'::jsonb,false,false,25,5,85) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('diadema','complementos','pelo','Diadema forrada de tela',5.9,'diadema','Forrada para no apretar detrás de las orejas.','[{"n":"Negro","c":"#2B2629"},{"n":"Burdeos","c":"#7B2335"},{"n":"Azul marino","c":"#24365C"},{"n":"Estampado flores","c":"flores"},{"n":"Rosa empolvado","c":"#E9B9C3"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,86) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('horquillas','complementos','pelo','Horquillas de moño (50 ud.)',1.95,'horquilla','Las de toda la vida, en caja con tapa.','[{"n":"Negro","c":"#2B2629"},{"n":"Marrón","c":"#6F4A31"},{"n":"Dorado","c":"#C9A54B"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,87) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('coleteros','complementos','pelo','Coleteros de tela (4 ud.)',3.5,'coletero','No dejan marca ni rompen el pelo.','[{"n":"Estampado flores","c":"flores"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Negro","c":"#2B2629"},{"n":"Multicolor","c":"linear"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'[]'::jsonb,false,false,25,5,88) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('capsula-ganchillo','capsulas','empezar','Cápsula Ganchillo fácil',14.5,'kit','Ganchillo de 4 mm, tres ovillos de algodón y el patrón de unos posavasos. Ideal para aprender.','[{"n":"Crudo","c":"#EFE6D2"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Turquesa","c":"#3FB5B0"}]'::jsonb,'color','[]'::jsonb,null,false,null,'Para empezar','["Ganchillo de 4 mm","3 ovillos de algodón de 50 g","Patrón de posavasos"]'::jsonb,false,false,25,5,89) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('capsula-otono','capsulas','temporada','Cápsula Otoño cálido',24.5,'kit','Calcetines de lana, panti tupido de 40 den y un fular liso, a juego entre sí.','[{"n":"Burdeos","c":"#7B2335"},{"n":"Camel","c":"#B98A55"},{"n":"Gris marengo","c":"#5C5F66"}]'::jsonb,'color','["P","M","G","XG"]'::jsonb,'talla',false,null,null,'["Calcetines de lana","Panti tupido 40 den","Fular liso"]'::jsonb,false,false,3,5,90) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('capsula-invierno','capsulas','temporada','Cápsula Invierno en casa',27.9,'kit','Leggins térmicos, calcetines de lana y bufanda de punto para estar a gusto en casa.','[{"n":"Gris perla","c":"#C9C9CC"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Azul marino","c":"#24365C"}]'::jsonb,'color','["P","M","G","XG"]'::jsonb,'talla',false,null,null,'["Leggins térmicos","Calcetines de lana","Bufanda de punto"]'::jsonb,false,true,25,5,91) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('capsula-detalle','capsulas','regalar','Cápsula Detalle',15.9,'panuelito','Pañuelo estampado y pendientes de perla, en caja con lazo. Un regalo resuelto.','[{"n":"Estampado flores","c":"flores"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Azul marino","c":"#24365C"}]'::jsonb,'color','[]'::jsonb,null,false,null,'Para regalar','["Pañuelo estampado de 70 × 70 cm","Pendientes de perla","Caja con lazo"]'::jsonb,false,false,25,5,92) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('capsula-tejer-compania','capsulas','regalar','Cápsula Para tejer en compañía',29.9,'kit','Dos juegos de agujas, cuatro ovillos y un patrón pensado para tejer de dos en dos.','[{"n":"Crudo","c":"#EFE6D2"},{"n":"Mostaza","c":"#D3A238"},{"n":"Verde menta","c":"#A8D8C0"}]'::jsonb,'color','[]'::jsonb,null,false,null,'Para regalar','["2 pares de agujas de bambú","4 ovillos de 100 g","Patrón para dos"]'::jsonb,false,false,3,5,93) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('leggins-termicos','complementos','medias','Leggins térmicos',9.9,'media','Interior afelpado que abriga sin abultar. Cintura alta y cómoda.','[{"n":"Negro","c":"#2B2629"},{"n":"Gris marengo","c":"#5C5F66"},{"n":"Marrón","c":"#6F4A31"},{"n":"Azul marino","c":"#24365C"}]'::jsonb,'color','["S","M","L","XL"]'::jsonb,'talla',false,null,null,'[]'::jsonb,false,false,25,5,94) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('calcetin-infantil','complementos','calcetines','Calcetín infantil de algodón (3 pares)',5.9,'calcetin','Algodón suave y puño que no aprieta, para el colegio y para casa.','[{"n":"Celeste","c":"#A8CDEB"},{"n":"Rosa empolvado","c":"#E9B9C3"},{"n":"Blanco","c":"#FFFFFF"},{"n":"Multicolor","c":"linear"}]'::jsonb,'color','["1-2 años","3-4 años","5-6 años","7-8 años"]'::jsonb,'talla',false,null,null,'[]'::jsonb,false,false,25,5,95) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('lana-merino','merceria','lanas','Lana merino 50 g',4.9,'ovillo','Lana merino fina y suave que no pica. Para jerséis, gorros y prendas de bebé.','[{"n":"Crudo","c":"#EFE6D2"},{"n":"Gris perla","c":"#C9C9CC"},{"n":"Camel","c":"#B98A55"},{"n":"Burdeos","c":"#7B2335"},{"n":"Azul marino","c":"#24365C"},{"n":"Verde botella","c":"#2F5D45"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["50 g, unos 125 m","100 % merino","Aguja recomendada 4 mm"]'::jsonb,false,false,3,5,96) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('tela-aida','merceria','lanas','Tela Aida para punto de cruz',6.9,'tela','Tela de cuadrícula marcada para bordar punto de cruz. Pieza de 50 × 50 cm.','[{"n":"Blanco","c":"#FFFFFF"},{"n":"Crudo","c":"#EFE6D2"},{"n":"Beige","c":"#D8C3A5"}]'::jsonb,'color','[]'::jsonb,null,false,null,null,'["50 × 50 cm","14 puntos por pulgada","Algodón"]'::jsonb,false,false,25,5,97) on conflict (id) do nothing;
insert into productos (id,cat,sub,nombre,precio,icono,descripcion,variantes,tipo_var,medidas,tipo_medida,por_metro,precios,etiqueta,detalles,destacado,novedad,uds,umbral,orden) values ('boton-nacar','merceria','botones','Botones de nácar (6 ud.)',2.4,'boton','Nácar natural con brillo suave, para camisas y blusas de vestir.','[{"n":"Nácar","c":"#F1ECE4"},{"n":"Blanco","c":"#FFFFFF"},{"n":"Crudo","c":"#EFE6D2"}]'::jsonb,'color','["12 mm","15 mm","18 mm"]'::jsonb,'medida',false,null,null,'["6 unidades","Nácar natural","2 agujeros"]'::jsonb,false,false,25,5,98) on conflict (id) do nothing;
insert into ajustes (clave,valor) values ('envio','4.95'::jsonb) on conflict (clave) do nothing;
insert into ajustes (clave,valor) values ('envioGratis','50'::jsonb) on conflict (clave) do nothing;
insert into ajustes (clave,valor) values ('plazoEnvio','"2 a 4 días laborables"'::jsonb) on conflict (clave) do nothing;
insert into ajustes (clave,valor) values ('horaCorte','14'::jsonb) on conflict (clave) do nothing;
insert into ajustes (clave,valor) values ('diasCambio','14'::jsonb) on conflict (clave) do nothing;
insert into ajustes (clave,valor) values ('horario','{"0":[],"1":[[10,14],[17,20]],"2":[[10,14],[17,20]],"3":[[10,14],[17,20]],"4":[[10,14],[17,20]],"5":[[10,14],[17,20]],"6":[[10,14],[17,20]]}'::jsonb) on conflict (clave) do nothing;
insert into ajustes (clave,valor) values ('festivos','["2026-12-08","2026-12-25","2027-01-01","2027-01-06"]'::jsonb) on conflict (clave) do nothing;
insert into ajustes (clave,valor) values ('vacaciones','false'::jsonb) on conflict (clave) do nothing;
insert into ajustes (clave,valor) values ('avisoTexto','""'::jsonb) on conflict (clave) do nothing;
insert into ajustes (clave,valor) values ('pagoPrueba','true'::jsonb) on conflict (clave) do nothing;

-- ===================== ACTUALIZACIÓN 1 (incluida) =====================
-- =====================================================================
-- La Valenciana · actualización 1 de la base de datos (16-11-2026)
-- Fotos de productos, gestión de accesos desde el panel y ajustes nuevos.
-- Pegar entero en Supabase → SQL Editor → New query → Run. Se puede repetir sin problema.
-- =====================================================================

-- ---------- FOTOS DE PRODUCTOS ----------
alter table productos add column if not exists fotos jsonb not null default '[]';
grant select (fotos) on productos to anon;

-- Carpeta pública «fotos» (cualquiera puede VER las fotos; solo el equipo puede subir o borrar)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('fotos', 'fotos', true, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = true, file_size_limit = 5242880, allowed_mime_types = array['image/jpeg','image/png','image/webp'];

drop policy if exists "fotos: el equipo sube" on storage.objects;
create policy "fotos: el equipo sube" on storage.objects for insert to authenticated
  with check (bucket_id = 'fotos' and public.puede_editar());
drop policy if exists "fotos: el equipo cambia" on storage.objects;
create policy "fotos: el equipo cambia" on storage.objects for update to authenticated
  using (bucket_id = 'fotos' and public.puede_editar());
drop policy if exists "fotos: el equipo borra" on storage.objects;
create policy "fotos: el equipo borra" on storage.objects for delete to authenticated
  using (bucket_id = 'fotos' and public.puede_editar());
drop policy if exists "fotos: el equipo ve" on storage.objects;
create policy "fotos: el equipo ve" on storage.objects for select to authenticated
  using (bucket_id = 'fotos');

-- ---------- ACCESOS (se gestionan desde el panel) ----------
create or replace function es_jefa() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from admins where user_id = auth.uid() and rol = 'admin');
$$;

-- Personas con acceso, con su correo y su última entrada
create or replace function lista_admins()
returns table (user_id uuid, nombre text, rol text, email text, ultimo timestamptz)
language sql stable security definer set search_path = public, auth as $$
  select a.user_id, a.nombre, a.rol, u.email::text, u.last_sign_in_at
  from admins a join auth.users u on u.id = a.user_id
  where public.es_admin() order by a.nombre;
$$;

-- Cuentas creadas en el panel que aún no tienen acceso
create or replace function usuarios_pendientes()
returns table (user_id uuid, email text, creado timestamptz, confirmado boolean)
language sql stable security definer set search_path = public, auth as $$
  select u.id, u.email::text, u.created_at, u.email_confirmed_at is not null
  from auth.users u where public.es_jefa() and not exists (select 1 from admins a where a.user_id = u.id)
  order by u.created_at desc;
$$;

create or replace function dar_acceso(uid uuid, pnombre text, prol text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not es_jefa() then raise exception 'Solo la administración puede dar accesos.'; end if;
  if prol not in ('admin','pedidos','consulta') then raise exception 'Permiso no válido.'; end if;
  if uid = auth.uid() and prol <> 'admin' and (select count(*) from admins where rol = 'admin') <= 1 then
    raise exception 'Debe quedar al menos una persona con permiso de administración.'; end if;
  insert into admins (user_id, nombre, rol) values (uid, nullif(trim(pnombre),''), prol)
  on conflict (user_id) do update set nombre = coalesce(nullif(trim(excluded.nombre),''), admins.nombre), rol = excluded.rol;
end $$;

create or replace function quitar_acceso(uid uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not es_jefa() then raise exception 'Solo la administración puede quitar accesos.'; end if;
  if uid = auth.uid() then raise exception 'No puede quitarse el acceso a sí misma.'; end if;
  delete from admins where user_id = uid;
end $$;

revoke all on function lista_admins() from public, anon;
revoke all on function usuarios_pendientes() from public, anon;
revoke all on function dar_acceso(uuid,text,text) from public, anon;
revoke all on function quitar_acceso(uuid) from public, anon;
grant execute on function lista_admins(), usuarios_pendientes(), dar_acceso(uuid,text,text), quitar_acceso(uuid) to authenticated;

-- Solo la administración cambia ajustes y secciones (el resto del equipo, pedidos y productos)
drop policy if exists "admin escribe" on ajustes;
create policy "admin escribe" on ajustes for all to authenticated using (es_jefa()) with check (es_jefa());

-- ---------- AJUSTES NUEVOS (datos de contacto y cobros) ----------
insert into ajustes (clave, valor) values
  ('contacto', '{"tel":"924 67 08 39","whatsapp":"633 930 935","correo":"administracion@lavalencianamerceria.com","correoMerceria":"pedidos@lavalencianamerceria.com","correoComplementos":"pedidos@lavalencianacomplementos.com","calle":"Calle Moreno Nieto, 7","cp":"06200","ciudad":"Almendralejo","provincia":"Badajoz"}'::jsonb),
  ('pago', '{"clientId":"sb","prueba":true}'::jsonb)
on conflict (clave) do nothing;

-- ===================== ACTUALIZACIÓN 2 (incluida) =====================

-- ---------- CÓDIGOS DE DESCUENTO ----------
-- La tienda pregunta si un código existe y está en vigor. No ve la lista de códigos,
-- solo la respuesta para el código que escribe la clienta.
create or replace function comprobar_codigo(pcodigo text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('codigo', codigo, 'tipo', tipo, 'valor', valor) from codigos
  where codigo = upper(trim(pcodigo)) and activo and (hasta is null or hasta >= current_date);
$$;
revoke all on function comprobar_codigo(text) from public;
grant execute on function comprobar_codigo(text) to anon, authenticated;

-- ---------- AVISOS POR CORREO ----------
-- La base de datos llama a la función «avisos» (Edge Function) cuando entra un pedido
-- o cuando un producto baja de su mínimo. La función lee los datos y envía el correo.
create extension if not exists pg_net with schema extensions;

alter table pedidos   add column if not exists avisado boolean not null default false;
alter table productos add column if not exists aviso_stock timestamptz;

create or replace function avisar(cuerpo jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform net.http_post(
    url := 'https://stcgilzvgfyiqmdljhgn.supabase.co/functions/v1/avisos',
    body := cuerpo,
    headers := '{"Content-Type":"application/json"}'::jsonb);
exception when others then
  null;  -- un aviso que falla nunca debe impedir un pedido
end $$;
revoke all on function avisar(jsonb) from public, anon, authenticated;

create or replace function aviso_pedido() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.canal <> 'tienda' then perform avisar(jsonb_build_object('tipo', 'pedido', 'ref', new.ref)); end if;
  return new;
end $$;
drop trigger if exists pedidos_aviso on pedidos;
create trigger pedidos_aviso after insert on pedidos for each row execute function aviso_pedido();

create or replace function aviso_stock() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- solo al cruzar el mínimo (o al agotarse), no en cada cambio
  if new.visible and ((new.uds <= new.umbral and old.uds > old.umbral) or (new.uds <= 0 and old.uds > 0)) then
    perform avisar(jsonb_build_object('tipo', 'stock', 'id', new.id));
  end if;
  return new;
end $$;
drop trigger if exists productos_aviso on productos;
create trigger productos_aviso after update of uds on productos for each row execute function aviso_stock();

-- A quién avisar (se cambia en el panel → Ajustes → Avisos por correo)
insert into ajustes (clave, valor) values
  ('avisos', '{"correo":"administracion@lavalencianamerceria.com","pedidos":true,"stock":true}'::jsonb)
on conflict (clave) do nothing;

-- =====================================================================
-- La Valenciana · actualización 5 de la base de datos (30-11-2026)
-- Reorganiza Complementos:
-- 1. Retira «Lencería y ropa interior» (y borra sus productos de ejemplo, que no tenían foto real).
-- 2. Subsecciones de tercer nivel (columna «padre»): Abanicos › de novia, de ceremonia, de tejido batista,
--    clásicos, de madera y de 23 cm; Medias y pantis › Caballero; Invitadas y ceremonia › Comuniones niñas;
--    Caballero › Carteras, Gorras, Paraguas, Calcetines de ejecutivo.
-- 3. Secciones nuevas: Invitadas y ceremonia, Guantes y Caballero.
-- 4. Un producto puede salir en más de una sección (columna «tambien»): el calcetín de ejecutivo sale en
--    Caballero, en Medias y pantis › Caballero y en Calcetines.
-- Pegar entero en Supabase → SQL Editor → New query → Run. Se puede repetir sin problema.
-- =====================================================================

-- ---------- COLUMNAS NUEVAS ----------
alter table subcategorias add column if not exists padre text references subcategorias(id) on update cascade on delete set null;
alter table productos add column if not exists tambien jsonb not null default '[]';
grant select (tambien) on productos to anon;

-- ---------- 1. FUERA «LENCERÍA Y ROPA INTERIOR» ----------
-- (los movimientos de stock de esos productos se conservan, sin el enlace al producto)
delete from productos where sub = 'lenceria';
delete from subcategorias where id = 'lenceria';

-- ---------- 2 y 3. SECCIONES ----------
insert into subcategorias (id,cat,nombre,texto,orden,padre) values
  ('invitadas','complementos','Invitadas y ceremonia','Para bodas, bautizos y comuniones: tocados, bolsos de fiesta, chales y todo lo que completa el vestido.',0,null),
  ('comuniones','complementos','Comuniones niñas','Detalles para el día de la Primera Comunión: guantes, diademas, limosneras, medias y calcetines de ceremonia.',0,'invitadas'),
  ('medias-caballero','complementos','Caballero','Calcetines de ejecutivo y de vestir para caballero.',0,'medias'),
  ('abanicos-novia','complementos','Abanicos de novia','Blancos, marfil y de encaje para el día de la boda.',0,'abanicos'),
  ('abanicos-ceremonia','complementos','Abanicos de ceremonia','Para madrinas e invitadas: encaje, seda y colores a juego con el vestido.',1,'abanicos'),
  ('abanicos-batista','complementos','Abanicos de tejido batista','Con país de batista, una tela fina y ligera de algodón o hilo, lisa o bordada.',2,'abanicos'),
  ('abanicos-clasicos','complementos','Abanicos clásicos','Los de toda la vida, pintados y estampados, para el verano.',3,'abanicos'),
  ('abanicos-madera','complementos','Abanicos de madera','Con varillaje de madera, lisa, calada o pintada.',4,'abanicos'),
  ('abanicos-23','complementos','Abanicos de 23 cm','El tamaño más cómodo para llevar en el bolso.',5,'abanicos'),
  ('guantes','complementos','Guantes','De piel, de punto y de ceremonia, para el frío y para las fiestas.',0,null),
  ('caballero','complementos','Caballero','Solo para él: carteras, gorras, paraguas y calcetines de ejecutivo.',0,null),
  ('caballero-carteras','complementos','Carteras','Carteras y billeteras de caballero.',0,'caballero'),
  ('caballero-gorras','complementos','Gorras','Gorras y boinas de caballero.',1,'caballero'),
  ('caballero-paraguas','complementos','Paraguas','Paraguas de caballero, plegables y de bastón.',2,'caballero'),
  ('caballero-calcetines','complementos','Calcetines de ejecutivo','Calcetín de vestir fino, de hilo de Escocia, que no se cae.',3,'caballero')
on conflict (id) do update set padre = excluded.padre;

update subcategorias set texto = 'De novia, de ceremonia, de batista, clásicos y de madera, y su funda.' where id = 'abanicos';
update subcategorias set texto = 'Transparentes, tupidas y de descanso, en todas las tallas. También calcetines de caballero.' where id = 'medias';

-- orden de las secciones de primer nivel de Complementos (como en el menú de la tienda)
update subcategorias s set orden = o.n from (values
  ('invitadas',0),('medias',1),('calcetines',2),('panuelos',3),('bolsos',4),('bisuteria',5),
  ('abanicos',6),('guantes',7),('caballero',8),('paraguas',9),('pelo',10)) as o(id,n)
where s.id = o.id;

-- ---------- 4. PRODUCTOS EN SU NUEVA SECCIÓN ----------
update productos set sub = 'caballero-calcetines', tambien = '["medias-caballero","calcetines"]' where id = 'calcetin-ejecutivo';
update productos set sub = 'abanicos-madera', tambien = '["abanicos-clasicos","abanicos-23"]' where id = 'abanico-madera';
