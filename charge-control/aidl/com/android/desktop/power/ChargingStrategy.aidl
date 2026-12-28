package com.android.desktop.power;

import com.android.desktop.power.SustainParams;

@VintfStability
union ChargingStrategy {
    SustainParams sustainParams;
    int reducedRateMilliamps;
}
