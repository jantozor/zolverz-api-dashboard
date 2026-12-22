INSERT INTO catalog.items (id, group_id, name) VALUES
    (md5('demo.watch')::uuid, md5('demo.coop')::uuid, 'Field watch'),
    (md5('demo.tv')::uuid, md5('demo.workshop')::uuid, 'Workshop TV')
ON CONFLICT (id) DO NOTHING;

INSERT INTO catalog.item_translations (item_id, group_id, lang, name)
SELECT i.id, i.group_id, t.lang, t.name
FROM (VALUES
    ('demo.watch', 'es', 'Reloj de campo'),
    ('demo.watch', 'de', 'Felduhr'),
    ('demo.tv', 'es', 'Televisor del taller'),
    ('demo.tv', 'de', 'Werkstattfernseher')
) AS t(seed_id, lang, name)
JOIN catalog.items i ON i.id = md5(t.seed_id)::uuid
WHERE t.lang <> iam.default_language()
ON CONFLICT (item_id, lang) DO NOTHING;

INSERT INTO catalog.elements (id, key, type, name, description, data) VALUES
    (md5('demo.project')::uuid, 'demo_screen_project', 'projects', 'Workshop TV repair',
     'Replace the damaged workshop screen.', '{"phase":"testing"}'),
    (md5('demo.chat')::uuid, 'demo_repair_chat', 'conversations', 'Repair team', NULL, '{}'),
    (md5('demo.task')::uuid, 'demo_watch_test', 'tasks', 'Test the field watch',
     'Check the seal before returning the watch.', '{"checklist":["Inspect gasket","Test water resistance"]}'),
    (md5('demo.panel')::uuid, 'demo_lcd_panel', 'products', 'Replacement LCD panel',
     'A spare panel for a 32-inch TV.', '{"size_inches":32}'),
    (md5('demo.delivery')::uuid, 'demo_delivery', 'traffic', 'Workshop delivery',
     'An inbound parts shipment.', '{"direction":"inbound","packages":2}'),
    (md5('demo.message')::uuid, 'demo_bench_message', 'messages', 'Bench update',
     'The watch passed the pressure test.', '{"channel":"workshop"}'),
    (md5('demo.mail')::uuid, 'demo_pickup_mail', 'mails', 'Ready for collection',
     'Pickup confirmation for the customer.', '{"subject":"Your repair is ready"}'),
    (md5('demo.clinic')::uuid, 'demo_repair_clinic', 'events', 'Saturday repair clinic',
     'An open bench session for visitors.', '{"capacity":12}'),
    (md5('demo.folder')::uuid, 'demo_manuals', 'folders', 'Service manuals',
     'Repair documentation for the workshop.', '{"path":"manuals/"}'),
    (md5('demo.file')::uuid, 'demo_panel_manual', 'files', 'Panel fitting guide',
     'The service manual for the replacement panel.', '{"filename":"lcd-32.pdf","media_type":"application/pdf"}'),
    (md5('demo.article')::uuid, 'demo_seal_article', 'articles', 'How to inspect a watch seal',
     'A short guide for repair volunteers.', '{"topics":["watches","seals"]}'),
    (md5('demo.notice')::uuid, 'demo_pickup_notice', 'content', 'Collection instructions',
     'Bring the repair receipt when collecting equipment.', '{"format":"plain_text"}'),
    (md5('demo.card')::uuid, 'demo_stock_card', 'component', 'Stock count card',
     'Displays the number of spare panels.', '{"unit":"panels"}'),
    (md5('demo.page')::uuid, 'demo_workshop_page', 'page', 'Workshop opening hours',
     'Public information about visits.', '{"slug":"workshop-hours"}'),
    (md5('demo.skill')::uuid, 'demo_soldering', 'skills', 'Precision soldering',
     'Repair small electronic connections.', '{"tools":["iron","magnifier"]}'),
    (md5('demo.badge')::uuid, 'demo_first_repair', 'badges', 'First repair',
     'Recognition for finishing a first repair.', '{"repairs_required":1}'),
    (md5('demo.supplier')::uuid, 'demo_parts_supplier', 'connections', 'Parts supplier',
     'A supplier relationship for spare panels.', '{"category":"electronics"}'),
    (md5('demo.alert')::uuid, 'demo_stock_alert', 'notifications', 'Low panel stock',
     'Reorder panels when stock reaches the threshold.', '{"threshold":3}')
ON CONFLICT (id) DO NOTHING;

INSERT INTO catalog.elements (id, key, type, contact_kind, name)
VALUES (md5('demo.contact')::uuid, 'demo_customer', 'contacts', 'person', 'Olivia Chen')
ON CONFLICT (id) DO NOTHING;

-- Each translation owns its complete JSON object, including an intentionally empty one.
INSERT INTO catalog.element_translations (element_id, lang, name, description, data)
SELECT md5(t.seed_id)::uuid, t.lang, t.name, t.description, t.data::jsonb
FROM (VALUES
    ('demo.project', 'de', 'Werkstatt-TV reparieren', 'Beschädigten Bildschirm ersetzen.', '{"phase":"Prüfung"}'),
    ('demo.project', 'es', 'Reparación del televisor', 'Cambiar la pantalla del taller.', '{"fase":"pruebas"}'),
    ('demo.task', 'de', 'Felduhr prüfen', 'Dichtung vor der Rückgabe prüfen.', '{"prüfschritte":["Dichtung prüfen","Wasserdichtigkeit testen"]}'),
    ('demo.task', 'es', 'Revisar el reloj', 'Comprobar el sello antes de devolver el reloj.', '{}')
) AS t(seed_id, lang, name, description, data)
WHERE t.lang <> iam.default_language()
ON CONFLICT (element_id, lang) DO NOTHING;
