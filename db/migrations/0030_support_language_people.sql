-- Support (owner, 20 Dec 2026): each case in the language selected in the person's Messenger (Bulgarian or English),
-- which the support eAgent answers in; and the people who take escalated cases from their own Messenger (Averato support staff), with support's rights over the queue and nothing else.
ALTER TABLE support_cases ADD COLUMN language TEXT NOT NULL DEFAULT 'en' CHECK (language IN ('bg', 'en'));
CREATE TABLE support_people (
    participant_id  UUID PRIMARY KEY REFERENCES participants (participant_id),
    added_by        TEXT NOT NULL,
    added_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);
