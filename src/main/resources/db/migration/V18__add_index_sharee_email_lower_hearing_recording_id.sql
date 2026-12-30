CREATE INDEX IF NOT EXISTS idx_hearing_recording_sharee_email_lower_recording_id
    ON hearing_recording_sharee (lower(sharee_email), hearing_recording_id);
