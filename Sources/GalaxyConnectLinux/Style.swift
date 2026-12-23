/// The Mac app's look (DesignSystem/Theme.swift and Settings.swift) as GTK CSS. Colors are the
/// same tokens; SF Pro becomes Inter. The window carries `dark` or `light`.
enum Style {
    static let css = """
    window.galaxy.dark {
        --ground: #000000; --sidebar: #0A0A0B; --card: #0E0E10; --group: rgba(14,14,16,0.4);
        --fg: #F1F3F7; --muted: #A1A1AA; --faint: #71717A;
        --border: rgba(255,255,255,0.08); --border-soft: rgba(255,255,255,0.05); --input: rgba(255,255,255,0.11);
        --hover: #191A1D; --selected: rgba(255,255,255,0.07);
        --primary: #4F6EF0; --destructive: #F87171; --success: #34D399; --warning: #FBBF24;
    }
    window.galaxy.light {
        --ground: #FCFCFD; --sidebar: #F7F7F8; --card: #FFFFFF; --group: rgba(255,255,255,0.6);
        --fg: #18181B; --muted: #71717A; --faint: #A1A1AA;
        --border: #E4E4E7; --border-soft: #EFEFF1; --input: #D4D4D8;
        --hover: #F4F4F5; --selected: #ECECEE;
        --primary: #2F4FD9; --destructive: #DC2626; --success: #059669; --warning: #B45309;
    }

    window.galaxy, window.galaxy * { font-family: "Inter", "SF Pro Text", sans-serif; }
    window.galaxy { background: var(--ground); color: var(--fg); font-size: 13px; }
    window.galaxy .ground { background: var(--ground); }

    /* Title rows: 52 px, like the Mac's unified title bar. */
    .titlerow { min-height: 52px; padding: 0 10px 0 14px; }
    .apptitle { font-size: 13px; font-weight: 600; color: var(--fg); }
    .sidebartoggle { min-width: 28px; min-height: 22px; padding: 0; border-radius: 5px; background: none;
                     border: none; box-shadow: none; color: var(--muted); }
    .sidebartoggle:hover { background: var(--hover); color: var(--fg); }
    /* The window as on the Mac: rounded, a hairline border and a soft shadow. */
    window.galaxy.csd { border-radius: 12px; box-shadow: 0 8px 28px rgba(0,0,0,0.45), 0 0 0 1px rgba(255,255,255,0.12); }
    window.galaxy.light.csd { box-shadow: 0 8px 28px rgba(0,0,0,0.25), 0 0 0 1px rgba(0,0,0,0.15); }
    window.galaxy.csd.maximized, window.galaxy.csd.fullscreen, window.galaxy.csd.tiled { border-radius: 0; box-shadow: none; }
    windowcontrols button { min-width: 24px; min-height: 24px; padding: 0; margin: 0 2px; border-radius: 12px;
                            background: none; box-shadow: none; border: none; color: var(--muted); }
    windowcontrols button:hover { background: var(--hover); color: var(--fg); }

    /* Sidebar */
    .sidebar { background: var(--sidebar); }
    .nav { padding: 6px 10px 10px 10px; }
    .navrow { min-height: 28px; padding: 0 8px; border-radius: 6px; background: none; border: none;
              box-shadow: none; color: var(--muted); font-weight: 400; }
    .navrow:hover { background: var(--hover); color: var(--fg); }
    .navrow.selected { background: var(--selected); color: var(--fg); font-weight: 500; }
    .navrow image { color: var(--faint); }
    .navrow.selected image { color: var(--fg); }
    .grouplabel { font-size: 11px; font-weight: 500; color: var(--muted); padding: 4px 8px; }
    .sidebarbadge { font-size: 9.5px; font-weight: 600; color: var(--muted); background: var(--selected);
                    border-radius: 8px; padding: 0 5px; min-height: 15px; }
    paned > separator { min-width: 1px; background: transparent; }

    /* Pages: SettingsSection / SettingsGroup / SettingsRow. */
    .page { padding-top: 10px; padding-bottom: 24px; }
    .sectiontitle { font-size: 14px; font-weight: 600; color: var(--fg); padding: 0 12px; min-height: 28px; }
    .settingsgroup { background: var(--group); border: 1px solid var(--border); border-radius: 12px; }
    .settingsgroup > .row + .row { border-top: 1px solid var(--border-soft); }
    .row { padding: 12px 14px; min-height: 28px; }
    .row.dense { padding: 10px 14px; }
    .rowtitle { font-size: 13px; font-weight: 500; color: var(--fg); }
    .rowdetail { font-size: 12px; color: var(--muted); }
    .note { font-size: 12px; color: var(--muted); padding: 0 12px; }
    .error { font-size: 12px; color: var(--destructive); padding: 0 12px; }
    .icontile { min-width: 28px; min-height: 28px; border-radius: 7px; background: var(--hover); color: var(--muted); }
    .thumb { border-radius: 7px; border: 1px solid var(--border); }
    .badge { font-size: 10.5px; font-weight: 500; color: var(--muted); border: 1px solid var(--border);
             border-radius: 5px; padding: 0 6px; min-height: 18px; }

    /* Buttons (OutlineButtonStyle, PrimaryButtonStyle, IconButtonStyle). */
    button.outline, button.primary, button.iconbutton {
        min-height: 28px; padding: 0 10px; border-radius: 8px; font-size: 12.5px; font-weight: 500;
        box-shadow: none; background-image: none; }
    button.outline { background: var(--card); color: var(--fg); border: 1px solid var(--input); }
    button.outline:hover { background: var(--hover); }
    button.outline.destructive { color: var(--destructive); }
    button.primary { background: var(--primary); color: white; border: none; padding: 0 12px; }
    button.primary:hover { background: mix(var(--primary), white, 0.08); }
    button.iconbutton { min-width: 28px; padding: 0; background: var(--card); color: var(--fg); border: 1px solid var(--input); }
    button.iconbutton:hover { background: var(--hover); }
    button:disabled { opacity: 0.45; }
    button.link { padding: 0; min-height: 0; background: none; border: none; box-shadow: none; color: var(--primary); font-size: 12.5px; }

    /* Controls */
    switch { min-width: 32px; min-height: 18px; border-radius: 9px; background: var(--input); border: none; box-shadow: none; }
    switch:checked { background: var(--primary); }
    switch slider { min-width: 14px; min-height: 14px; margin: 2px; border-radius: 7px; background: white; box-shadow: none; border: none; }
    switch:disabled { opacity: 0.45; }
    dropdown > button, .segmented > button, entry {
        min-height: 26px; border-radius: 7px; font-size: 12.5px; background: var(--card);
        border: 1px solid var(--input); box-shadow: none; color: var(--fg); background-image: none; }
    dropdown > button { padding: 0 8px; }
    .segmented > button { border-radius: 0; padding: 0 12px; margin-left: -1px; }
    .segmented > button:first-child { border-radius: 7px 0 0 7px; margin-left: 0; }
    .segmented > button:last-child { border-radius: 0 7px 7px 0; }
    .segmented > button:checked { background: var(--selected); font-weight: 600; }
    entry { padding: 0 8px; min-width: 200px; }
    entry:focus-within { border-color: var(--primary); }
    popover contents { background: var(--card); color: var(--fg); border: 1px solid var(--border); border-radius: 8px; }
    scrollbar { background: transparent; }

    /* Devices hub (DevicesPage): light on dark whatever the theme. */
    .hub { border-radius: 18px; border: 1px solid rgba(255,255,255,0.08); }
    .hubname { font-size: 14px; font-weight: 600; color: white; text-shadow: 0 0 4px rgba(0,0,0,0.4); }
    .hubhint { font-size: 13px; color: rgba(255,255,255,0.85); }
    .hubtray { background: rgba(0,0,0,0.28); border: 1px solid rgba(255,255,255,0.06); border-radius: 22px; padding: 16px 20px; }
    .trayname { font-size: 11.5px; color: rgba(255,255,255,0.9); }
    .traystatus { font-size: 10.5px; color: rgba(255,255,255,0.75); }
    .titlerow.overhub windowcontrols button { color: rgba(255,255,255,0.75); }
    .titlerow.overhub windowcontrols button:hover { background: rgba(255,255,255,0.12); color: white; }
    .titlebubble > box { background: rgba(40,40,44,0.72); border: 1px solid rgba(255,255,255,0.08); border-radius: 14px;
                     padding: 0 14px 0 5px; min-height: 28px; }
    .titlebubble .apptitle, .titlebubble .sidebartoggle { color: white; }
    menubutton.hubinfo > button { min-width: 28px; min-height: 28px; padding: 0; border-radius: 14px; box-shadow: none;
                                  background: rgba(40,40,44,0.72); border: 1px solid rgba(255,255,255,0.08); color: rgba(255,255,255,0.65); }
    menubutton.hubinfo > button:hover { color: white; }
    .hubinfolabel { font-size: 13px; font-weight: 700; font-family: "Inter", serif; }
    .tiptitle { font-size: 13px; font-weight: 600; }
    .tiptext { font-size: 12px; }
    .tipicon, .muted { color: var(--muted); }

    /* Device panel (DeviceSheet), over the dimmed window. */
    .scrim { background: rgba(0,0,0,0.35); }
    .sheet { background: var(--ground); border: 1px solid var(--border); border-radius: 24px; padding: 24px; margin-top: 52px;
             box-shadow: 0 20px 50px rgba(0,0,0,0.5); }
    .sheettitle { font-size: 16px; font-weight: 600; color: var(--fg); }
    .featurerule { background: var(--border); }
    button.sheetdone { font-size: 14px; font-weight: 600; border-radius: 18px; background: var(--hover);
                       border: 1px solid var(--border); box-shadow: none; color: var(--fg); background-image: none; }

    /* Tray panel (MenuBarMenu): T3 Code's dropdown menus, 28 px rows. */
    window.galaxy.traypanel { background: transparent; }
    .menupanel { background: var(--card); border: 1px solid var(--border); border-radius: 10px; padding: 4px; min-width: 300px; }
    .submenupanel { min-width: 240px; }
    popover.submenu contents { padding: 4px; border-radius: 8px; }
    .menulabel { font-size: 12px; font-weight: 500; color: var(--muted); padding: 6px 8px 4px 8px; }
    .nowplaying { padding: 2px 8px 6px 8px; }
    .menuseparator { min-height: 1px; background: var(--border); margin: 4px 0; }
    button.menurow { min-height: 28px; padding: 0 8px; border-radius: 4px; background: none; border: none; box-shadow: none;
                     background-image: none; }
    button.menurow:hover { background: var(--hover); }
    button.menurow:disabled { opacity: 0.5; }
    button.cliprow { padding: 4px 8px; }
    .menutitle { font-size: 13px; color: var(--fg); }
    .menushortcut { font-size: 11px; color: var(--muted); }
    .menuicon { color: var(--muted); }
    .menuchevron { color: var(--faint); }
    .statusdot { min-width: 7px; min-height: 7px; border-radius: 4px; background: var(--faint); }
    .statusdot.connected { background: var(--success); }
    .statusdot.searching { background: #F59E0B; }

    /* Onboarding (OnboardingView): the night sky in the orb's colours, dark whatever the theme. */
    .onboarding { color: white;
        background-color: #05050D;
        background-image: radial-gradient(circle farthest-side at 50% 22%, rgba(115,77,242,0.32), rgba(115,77,242,0.08) 50%, transparent),
                          radial-gradient(circle farthest-corner at 5% 105%, rgba(56,107,255,0.22), transparent 60%),
                          radial-gradient(circle farthest-corner at 98% 95%, rgba(115,77,242,0.16), transparent 45%); }
    .onboarding scrolledwindow, .onboarding stack { background: none; }
    .onbtitle { font-size: 26px; font-weight: 700; }
    .onbtitle.small { font-size: 22px; }
    .onbsubtitle { font-size: 14px; color: rgba(255,255,255,0.72); }
    .onbtiletitle { font-size: 13px; font-weight: 600; }
    .onbmuted { font-size: 12px; color: rgba(255,255,255,0.65); }
    .onbnote { font-size: 11.5px; color: rgba(255,255,255,0.6); }
    .onberror { font-size: 12px; color: #FF807A; }
    .onbaccent { color: #8CA6FF; }
    .onbsuccess { color: #34D399; }
    .onbavatar { border-radius: 48px; background: rgba(0,0,0,0.3); border: 1px solid rgba(255,255,255,0.1); color: rgba(255,255,255,0.9); }
    .onbgoal { min-width: 10px; min-height: 10px; border-radius: 6px; border: 1.5px solid rgba(255,255,255,0.45); }
    .onbgoaldone { font-size: 12px; color: rgba(255,255,255,0.9); }
    .onbdot { min-width: 6px; min-height: 6px; border-radius: 3px; background: rgba(255,255,255,0.25); }
    .onbdot.current { min-width: 18px; background: rgba(255,255,255,0.9); }
    button.onbbutton { min-height: 34px; padding: 0 16px; border-radius: 17px; font-size: 13px; font-weight: 600; color: white;
                       background: rgba(255,255,255,0.08); border: 1px solid rgba(255,255,255,0.14); box-shadow: none; background-image: none; }
    button.onbbutton.prominent { min-width: 120px; padding: 0 22px; background: #4F6EF0; border: none; }
    button.onbbutton:hover { background: rgba(255,255,255,0.14); }
    button.onbbutton.prominent:hover { background: mix(#4F6EF0, white, 0.08); }
    button.onbbutton:disabled { opacity: 0.4; }
    button.onblink { padding: 0; min-height: 0; background: none; border: none; box-shadow: none; font-size: 12.5px;
                     color: rgba(255,255,255,0.75); }
    button.onblink:hover { color: white; }

    /* Empty states (ContentUnavailableView). */
    .unavailable { padding: 60px 0; }
    .unavailable .title { font-size: 17px; font-weight: 600; color: var(--fg); }
    .unavailable image { color: var(--muted); }
    """
}
