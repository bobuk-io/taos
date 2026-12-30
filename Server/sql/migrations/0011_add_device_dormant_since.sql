-- Set while a device sleeps (unseen for TAO_DEVICE_DORMANT_DAYS); NULL while it is awake.
ALTER TABLE devices ADD COLUMN dormant_since INTEGER;
