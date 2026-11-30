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
