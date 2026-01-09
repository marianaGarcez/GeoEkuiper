sncb_stream (
    time_utc   BIGINT,
    device_id  BIGINT,
    Vbat       FLOAT,
    PCFA_mbar  FLOAT,
    PCFF_mbar  FLOAT,
    PCF1_mbar  FLOAT,
    PCF2_mbar  FLOAT,
    T1_mbar    FLOAT,
    T2_mbar    FLOAT,
    Code1      FLOAT,
    Code2      FLOAT,
    gps_speed  FLOAT,
    gps_lat    FLOAT,
    gps_lon    FLOAT
) WITH (
    TYPE       = "mqtt",
    DATASOURCE = "sncb/stream",
    FORMAT     = "json",
    CONF_KEY   = "default"
);
