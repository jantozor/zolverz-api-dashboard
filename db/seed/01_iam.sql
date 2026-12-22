-- Stable fixture IDs keep references independent of editable display names.
INSERT INTO iam.individuals (id, display_name, given_name, family_name, email, locale, time_zone)
VALUES
    (md5('demo.ines')::uuid, 'Inés Vidal', 'Inés', 'Vidal', 'ines@northline.example', 'es', 'Europe/Madrid'),
    (md5('demo.lukas')::uuid, 'Lukas Weber', 'Lukas', 'Weber', 'lukas@northline.example', 'de', 'Europe/Berlin'),
    (md5('demo.maya')::uuid, 'Maya Reed', 'Maya', 'Reed', 'maya@northline.example', 'en', 'Europe/London')
ON CONFLICT (id) DO NOTHING;

-- IAM creates each main manager's membership and maintains inherited memberships.
INSERT INTO iam.groups (id, name, description, main_manager_id)
VALUES
    (md5('demo.coop')::uuid, 'Northline Repair Co-op', 'Community electronics repair cooperative.', md5('demo.ines')::uuid),
    (md5('demo.workshop')::uuid, 'Berlin Workshop', 'Bench testing and equipment maintenance.', md5('demo.lukas')::uuid)
ON CONFLICT (id) DO NOTHING;

INSERT INTO iam.group_subgroups (parent_id, child_id, role_id)
VALUES (md5('demo.coop')::uuid, md5('demo.workshop')::uuid, iam.system_role('member'))
ON CONFLICT (parent_id, child_id) DO NOTHING;

INSERT INTO iam.group_members (group_id, individual_id, role_id)
VALUES (md5('demo.workshop')::uuid, md5('demo.maya')::uuid, iam.system_role('editor'))
ON CONFLICT ON CONSTRAINT uq_group_member DO NOTHING;
