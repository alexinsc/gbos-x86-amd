package com.android.desktop.power;

import com.android.desktop.power.ChargingStrategy;

@VintfStability
interface IDesktopPowerChargeControl {
    void setChargingStrategy(in ChargingStrategy strategy);
}
