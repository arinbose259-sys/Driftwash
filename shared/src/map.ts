// Map definitions. Maps are data: rectangles of walkable floor, explicit openings (where doors sit),
// solid props, stations, ducts and cameras. The grid used for collision and sight is generated from this.

export interface Rect { x: number; y: number; w: number; h: number }
export interface Point { x: number; y: number }

export interface RoomDef { id: string; name: string; rect: Rect; floor: string; hasDoors: boolean }
export interface DoorDef { id: string; room: string; rect: Rect }
export interface StationDef { id: string; room: string; x: number; y: number; label: string }
export interface DuctDef { id: string; room: string; x: number; y: number; links: string[] }
export interface CameraDef { id: string; label: string; x: number; y: number }

export type TaskKind = 'common' | 'short' | 'long';
export type MinigameId =
  | 'swipe' | 'wires' | 'dials' | 'antenna' | 'sort' | 'purge' | 'pressure' | 'lever' | 'scan' | 'fuel_fetch' | 'fuel_pour'
  | 'download' | 'upload';

export interface TaskStageDef { station: string; minigame: MinigameId; minMs: number }
export interface TaskDef { id: string; name: string; kind: TaskKind; stages: TaskStageDef[]; visual?: 'scan' | 'lever' }

export interface MapDef {
  id: 'kelp' | 'ridge';
  name: string;
  width: number;
  height: number;
  rooms: RoomDef[];
  passages: Rect[]; // corridors and openings (walkable, not rooms)
  solids: Rect[]; // props that block movement but not sight
  doors: DoorDef[];
  stations: StationDef[];
  ducts: DuctDef[];
  cameras: CameraDef[];
  spawn: Point;
  emergency: Point; // centre of the emergency button
  monitors: string; // station id
  ops: string; // station id
  sabotage: { lights: string; comms: string; reactor: [string, string]; hull: [string, string] };
  tasks: TaskDef[];
}

const r = (x: number, y: number, w: number, h: number): Rect => ({ x, y, w, h });

// ---------------------------------------------------------------- Kelp Station (undersea research outpost)
export const KELP: MapDef = {
  id: 'kelp',
  name: 'Kelp Station',
  width: 76,
  height: 46,
  rooms: [
    { id: 'hydro', name: 'Hydroponics', rect: r(4, 3, 12, 9), floor: '#3d6b55', hasDoors: false },
    { id: 'galley', name: 'Galley', rect: r(30, 3, 16, 11), floor: '#5b6b7a', hasDoors: true },
    { id: 'lab', name: 'Lab', rect: r(60, 3, 12, 9), floor: '#4f6f86', hasDoors: false },
    { id: 'reactor', name: 'Reactor', rect: r(2, 17, 10, 13), floor: '#6b5a4a', hasDoors: true },
    { id: 'monitors', name: 'Monitors', rect: r(16, 19, 7, 7), floor: '#4a5068', hasDoors: true },
    { id: 'clinic', name: 'Clinic', rect: r(26, 18, 8, 7), floor: '#5e7d80', hasDoors: true },
    { id: 'ops', name: 'Ops', rect: r(42, 19, 10, 8), floor: '#55607a', hasDoors: false },
    { id: 'comms', name: 'Comms', rect: r(56, 17, 10, 8), floor: '#4b5d70', hasDoors: false },
    { id: 'ballast', name: 'Ballast', rect: r(4, 34, 12, 9), floor: '#435a66', hasDoors: true },
    { id: 'generator', name: 'Generator', rect: r(19, 34, 10, 9), floor: '#6a6247', hasDoors: true },
    { id: 'storage', name: 'Storage', rect: r(32, 33, 16, 11), floor: '#5d5a52', hasDoors: true },
    { id: 'dock', name: 'Dock', rect: r(54, 32, 16, 11), floor: '#3f5f73', hasDoors: false },
  ],
  passages: [
    r(16, 6, 1, 3), r(17, 6, 12, 3), r(29, 6, 1, 3), // hydro—galley
    r(46, 6, 1, 3), r(47, 6, 12, 3), r(59, 6, 1, 3), // galley—lab
    r(36, 14, 4, 1), r(36, 15, 4, 17), r(36, 32, 4, 1), // galley—spine—storage
    r(34, 20, 2, 3), // clinic—spine
    r(40, 21, 2, 3), // spine—ops
    r(7, 12, 3, 1), r(7, 13, 3, 3), r(7, 16, 3, 1), // hydro—reactor
    r(12, 21, 1, 3), r(13, 21, 2, 3), r(15, 21, 1, 3), // reactor—monitors
    r(23, 21, 1, 3), r(24, 21, 1, 3), r(25, 21, 1, 3), // monitors—clinic
    r(7, 30, 3, 1), r(7, 31, 3, 2), r(7, 33, 3, 1), // reactor—ballast
    r(16, 37, 1, 3), r(17, 37, 1, 3), r(18, 37, 1, 3), // ballast—generator
    r(29, 37, 1, 3), r(30, 37, 1, 3), r(31, 37, 1, 3), // generator—storage
    r(62, 12, 3, 1), r(62, 13, 3, 3), r(62, 16, 3, 1), // lab—comms
    r(52, 21, 1, 3), r(53, 21, 2, 3), r(55, 21, 1, 3), // ops—comms
    r(48, 36, 1, 3), r(49, 36, 4, 3), r(53, 36, 1, 3), // storage—dock
    r(60, 25, 3, 1), r(60, 26, 3, 5), r(60, 31, 3, 1), // comms—dock
  ],
  solids: [r(36, 7, 4, 3), r(31, 4, 2, 1), r(43, 4, 2, 1), r(44, 22, 4, 2), r(37, 37, 2, 2), r(42, 39, 3, 2)],
  doors: [
    { id: 'galley_w', room: 'galley', rect: r(29, 6, 1, 3) },
    { id: 'galley_e', room: 'galley', rect: r(46, 6, 1, 3) },
    { id: 'galley_s', room: 'galley', rect: r(36, 14, 4, 1) },
    { id: 'reactor_n', room: 'reactor', rect: r(7, 16, 3, 1) },
    { id: 'reactor_e', room: 'reactor', rect: r(12, 21, 1, 3) },
    { id: 'reactor_s', room: 'reactor', rect: r(7, 30, 3, 1) },
    { id: 'monitors_w', room: 'monitors', rect: r(15, 21, 1, 3) },
    { id: 'monitors_e', room: 'monitors', rect: r(23, 21, 1, 3) },
    { id: 'clinic_w', room: 'clinic', rect: r(25, 21, 1, 3) },
    { id: 'clinic_e', room: 'clinic', rect: r(34, 20, 1, 3) },
    { id: 'ballast_n', room: 'ballast', rect: r(7, 33, 3, 1) },
    { id: 'ballast_e', room: 'ballast', rect: r(16, 37, 1, 3) },
    { id: 'generator_w', room: 'generator', rect: r(18, 37, 1, 3) },
    { id: 'generator_e', room: 'generator', rect: r(29, 37, 1, 3) },
    { id: 'storage_n', room: 'storage', rect: r(36, 32, 4, 1) },
    { id: 'storage_w', room: 'storage', rect: r(31, 37, 1, 3) },
    { id: 'storage_e', room: 'storage', rect: r(48, 36, 1, 3) },
  ],
  stations: [
    { id: 'reactor_dials', room: 'reactor', x: 10, y: 17, label: 'Core Dials' },
    { id: 'comms_antenna', room: 'comms', x: 58, y: 17, label: 'Antenna Array' },
    { id: 'lab_samples', room: 'lab', x: 66, y: 3, label: 'Sample Rack' },
    { id: 'hydro_filter', room: 'hydro', x: 5, y: 3, label: 'Water Filter' },
    { id: 'storage_filter', room: 'storage', x: 46, y: 33, label: 'Air Filter' },
    { id: 'ballast_valve', room: 'ballast', x: 10, y: 34, label: 'Pressure Valve' },
    { id: 'dock_lever', room: 'dock', x: 66, y: 32, label: 'Flush Lever' },
    { id: 'ops_badge', room: 'ops', x: 43, y: 19, label: 'Badge Reader' },
    { id: 'generator_wires', room: 'generator', x: 21, y: 34, label: 'Junction Box' },
    { id: 'galley_wires', room: 'galley', x: 40, y: 3, label: 'Junction Box' },
    { id: 'clinic_scanner', room: 'clinic', x: 29, y: 21, label: 'Bio Scanner' },
    { id: 'storage_fuel', room: 'storage', x: 33, y: 33, label: 'Fuel Tanks' },
    { id: 'generator_fuel', room: 'generator', x: 26, y: 34, label: 'Generator Intake' },
    { id: 'lab_terminal', room: 'lab', x: 70, y: 3, label: 'Lab Terminal' },
    { id: 'hydro_terminal', room: 'hydro', x: 12, y: 3, label: 'Grow Terminal' },
    { id: 'ops_uplink', room: 'ops', x: 50, y: 19, label: 'Uplink' },
    { id: 'monitors_console', room: 'monitors', x: 19, y: 19, label: 'Monitors' },
    { id: 'ops_table', room: 'ops', x: 46, y: 24, label: 'Ops Map' },
    { id: 'generator_lights', room: 'generator', x: 28, y: 39, label: 'Light Panel' },
    { id: 'comms_tuner', room: 'comms', x: 65, y: 21, label: 'Comms Tuner' },
    { id: 'reactor_pad_a', room: 'reactor', x: 2, y: 19, label: 'Core Seal A' },
    { id: 'reactor_pad_b', room: 'reactor', x: 2, y: 27, label: 'Core Seal B' },
    { id: 'hull_ops', room: 'ops', x: 51, y: 25, label: 'Hull Keypad' },
    { id: 'hull_dock', room: 'dock', x: 69, y: 38, label: 'Hull Keypad' },
  ],
  ducts: [
    { id: 'd_hydro', room: 'hydro', x: 14, y: 10, links: ['d_reactor', 'd_ballast'] },
    { id: 'd_reactor', room: 'reactor', x: 3, y: 28, links: ['d_hydro', 'd_ballast'] },
    { id: 'd_ballast', room: 'ballast', x: 14, y: 35, links: ['d_hydro', 'd_reactor'] },
    { id: 'd_monitors', room: 'monitors', x: 17, y: 24, links: ['d_clinic', 'd_generator'] },
    { id: 'd_clinic', room: 'clinic', x: 32, y: 19, links: ['d_monitors', 'd_generator'] },
    { id: 'd_generator', room: 'generator', x: 27, y: 41, links: ['d_monitors', 'd_clinic'] },
    { id: 'd_ops', room: 'ops', x: 50, y: 25, links: ['d_comms', 'd_lab'] },
    { id: 'd_comms', room: 'comms', x: 64, y: 18, links: ['d_ops', 'd_lab'] },
    { id: 'd_lab', room: 'lab', x: 70, y: 10, links: ['d_ops', 'd_comms'] },
    { id: 'd_storage', room: 'storage', x: 46, y: 42, links: ['d_dock', 'd_galley'] },
    { id: 'd_dock', room: 'dock', x: 55, y: 41, links: ['d_storage', 'd_galley'] },
    { id: 'd_galley', room: 'galley', x: 31, y: 12, links: ['d_storage', 'd_dock'] },
  ],
  cameras: [
    { id: 'cam_north', label: 'North Hall', x: 23, y: 7.5 },
    { id: 'cam_spine', label: 'Spine', x: 38, y: 24 },
    { id: 'cam_east', label: 'Cargo Way', x: 51, y: 37.5 },
    { id: 'cam_west', label: 'West Shaft', x: 8.5, y: 31.5 },
  ],
  spawn: { x: 38, y: 8.5 },
  emergency: { x: 38, y: 8.5 },
  monitors: 'monitors_console',
  ops: 'ops_table',
  sabotage: { lights: 'generator_lights', comms: 'comms_tuner', reactor: ['reactor_pad_a', 'reactor_pad_b'], hull: ['hull_ops', 'hull_dock'] },
  tasks: [
    { id: 'swipe_badge', name: 'Swipe Badge', kind: 'common', stages: [{ station: 'ops_badge', minigame: 'swipe', minMs: 900 }] },
    { id: 'reroute_power', name: 'Reroute Power', kind: 'common', stages: [
      { station: 'generator_wires', minigame: 'wires', minMs: 1200 },
      { station: 'galley_wires', minigame: 'wires', minMs: 1200 },
    ] },
    { id: 'calibrate_dials', name: 'Calibrate Dials', kind: 'short', stages: [{ station: 'reactor_dials', minigame: 'dials', minMs: 1500 }] },
    { id: 'align_antenna', name: 'Align Antenna', kind: 'short', stages: [{ station: 'comms_antenna', minigame: 'antenna', minMs: 1200 }] },
    { id: 'sort_samples', name: 'Sort Samples', kind: 'short', stages: [{ station: 'lab_samples', minigame: 'sort', minMs: 2000 }] },
    { id: 'purge_water', name: 'Purge Water Filter', kind: 'short', stages: [{ station: 'hydro_filter', minigame: 'purge', minMs: 1500 }] },
    { id: 'purge_air', name: 'Purge Air Filter', kind: 'short', stages: [{ station: 'storage_filter', minigame: 'purge', minMs: 1500 }] },
    { id: 'bleed_valve', name: 'Bleed Valve', kind: 'short', stages: [{ station: 'ballast_valve', minigame: 'pressure', minMs: 1500 }] },
    { id: 'flush_dock', name: 'Flush Dock', kind: 'short', visual: 'lever', stages: [{ station: 'dock_lever', minigame: 'lever', minMs: 2500 }] },
    { id: 'bio_scan', name: 'Bio Scan', kind: 'long', visual: 'scan', stages: [{ station: 'clinic_scanner', minigame: 'scan', minMs: 9500 }] },
    { id: 'fuel_generator', name: 'Fuel Generator', kind: 'long', stages: [
      { station: 'storage_fuel', minigame: 'fuel_fetch', minMs: 2500 },
      { station: 'generator_fuel', minigame: 'fuel_pour', minMs: 2500 },
    ] },
    { id: 'sync_lab', name: 'Sync Lab Data', kind: 'long', stages: [
      { station: 'lab_terminal', minigame: 'download', minMs: 7500 },
      { station: 'ops_uplink', minigame: 'upload', minMs: 7500 },
    ] },
    { id: 'sync_hydro', name: 'Sync Grow Data', kind: 'long', stages: [
      { station: 'hydro_terminal', minigame: 'download', minMs: 7500 },
      { station: 'ops_uplink', minigame: 'upload', minMs: 7500 },
    ] },
  ],
};

// ---------------------------------------------------------------- Ridge Outpost (compact mountain relay)
export const RIDGE: MapDef = {
  id: 'ridge',
  name: 'Ridge Outpost',
  width: 54,
  height: 36,
  rooms: [
    { id: 'lodge', name: 'Lodge', rect: r(20, 3, 14, 10), floor: '#6a5d52', hasDoors: true },
    { id: 'greenhouse', name: 'Greenhouse', rect: r(3, 3, 11, 8), floor: '#4a6b48', hasDoors: false },
    { id: 'relay', name: 'Relay', rect: r(40, 3, 11, 8), floor: '#4c5c74', hasDoors: false },
    { id: 'boiler', name: 'Boiler', rect: r(2, 15, 10, 10), floor: '#6e5440', hasDoors: true },
    { id: 'watch', name: 'Watch Room', rect: r(16, 17, 7, 6), floor: '#4a4f66', hasDoors: true },
    { id: 'infirmary', name: 'Infirmary', rect: r(30, 16, 8, 7), floor: '#5b7a7c', hasDoors: true },
    { id: 'control', name: 'Control', rect: r(42, 15, 9, 9), floor: '#566079', hasDoors: false },
    { id: 'depot', name: 'Depot', rect: r(14, 27, 14, 7), floor: '#5c584f', hasDoors: true },
    { id: 'hangar', name: 'Hangar', rect: r(34, 27, 16, 7), floor: '#47606f', hasDoors: false },
  ],
  passages: [
    r(14, 6, 1, 3), r(15, 6, 4, 3), r(19, 6, 1, 3), // greenhouse—lodge
    r(34, 6, 1, 3), r(35, 6, 4, 3), r(39, 6, 1, 3), // lodge—relay
    r(7, 11, 3, 1), r(7, 12, 3, 2), r(7, 14, 3, 1), // greenhouse—boiler
    r(25, 13, 4, 1), r(25, 14, 4, 12), r(25, 26, 3, 1), // lodge—spine—depot
    r(12, 19, 1, 3), r(13, 19, 2, 3), r(15, 19, 1, 3), // boiler—watch
    r(23, 19, 2, 3), // watch—spine
    r(29, 18, 1, 3), // spine—infirmary
    r(38, 18, 1, 3), r(39, 18, 2, 3), r(41, 18, 1, 3), // infirmary—control
    r(45, 11, 3, 1), r(45, 12, 3, 2), r(45, 14, 3, 1), // relay—control
    r(28, 29, 1, 3), r(29, 29, 4, 3), r(33, 29, 1, 3), // depot—hangar
    r(45, 24, 3, 1), r(45, 25, 3, 1), r(45, 26, 3, 1), // control—hangar
  ],
  solids: [r(25, 7, 4, 2), r(33, 20, 2, 1), r(19, 30, 3, 2), r(40, 30, 3, 2)],
  doors: [
    { id: 'lodge_w', room: 'lodge', rect: r(19, 6, 1, 3) },
    { id: 'lodge_e', room: 'lodge', rect: r(34, 6, 1, 3) },
    { id: 'lodge_s', room: 'lodge', rect: r(25, 13, 4, 1) },
    { id: 'boiler_n', room: 'boiler', rect: r(7, 14, 3, 1) },
    { id: 'boiler_e', room: 'boiler', rect: r(12, 19, 1, 3) },
    { id: 'watch_w', room: 'watch', rect: r(15, 19, 1, 3) },
    { id: 'watch_e', room: 'watch', rect: r(23, 19, 1, 3) },
    { id: 'infirmary_w', room: 'infirmary', rect: r(29, 18, 1, 3) },
    { id: 'infirmary_e', room: 'infirmary', rect: r(38, 18, 1, 3) },
    { id: 'depot_n', room: 'depot', rect: r(25, 26, 3, 1) },
    { id: 'depot_e', room: 'depot', rect: r(28, 29, 1, 3) },
  ],
  stations: [
    { id: 'boiler_dials', room: 'boiler', x: 10, y: 15, label: 'Boiler Dials' },
    { id: 'relay_antenna', room: 'relay', x: 42, y: 3, label: 'Antenna Array' },
    { id: 'infirmary_samples', room: 'infirmary', x: 36, y: 16, label: 'Sample Rack' },
    { id: 'greenhouse_filter', room: 'greenhouse', x: 4, y: 3, label: 'Water Filter' },
    { id: 'depot_valve', room: 'depot', x: 15, y: 27, label: 'Pressure Valve' },
    { id: 'hangar_lever', room: 'hangar', x: 48, y: 27, label: 'De-ice Lever' },
    { id: 'control_badge', room: 'control', x: 43, y: 15, label: 'Badge Reader' },
    { id: 'boiler_wires', room: 'boiler', x: 3, y: 15, label: 'Junction Box' },
    { id: 'lodge_wires', room: 'lodge', x: 31, y: 3, label: 'Junction Box' },
    { id: 'infirmary_scanner', room: 'infirmary', x: 32, y: 21, label: 'Bio Scanner' },
    { id: 'depot_fuel', room: 'depot', x: 26, y: 27, label: 'Fuel Drums' },
    { id: 'boiler_fuel', room: 'boiler', x: 6, y: 24, label: 'Boiler Intake' },
    { id: 'greenhouse_terminal', room: 'greenhouse', x: 11, y: 3, label: 'Grow Terminal' },
    { id: 'control_uplink', room: 'control', x: 50, y: 15, label: 'Uplink' },
    { id: 'watch_console', room: 'watch', x: 19, y: 17, label: 'Monitors' },
    { id: 'control_table', room: 'control', x: 46, y: 20, label: 'Ops Map' },
    { id: 'depot_lights', room: 'depot', x: 14, y: 31, label: 'Light Panel' },
    { id: 'relay_tuner', room: 'relay', x: 50, y: 7, label: 'Comms Tuner' },
    { id: 'boiler_pad_a', room: 'boiler', x: 2, y: 17, label: 'Core Seal A' },
    { id: 'boiler_pad_b', room: 'boiler', x: 2, y: 23, label: 'Core Seal B' },
    { id: 'hull_control', room: 'control', x: 50, y: 23, label: 'Hull Keypad' },
    { id: 'hull_hangar', room: 'hangar', x: 35, y: 33, label: 'Hull Keypad' },
  ],
  ducts: [
    { id: 'd_greenhouse', room: 'greenhouse', x: 12, y: 9, links: ['d_boiler', 'd_watch'] },
    { id: 'd_boiler', room: 'boiler', x: 10, y: 23, links: ['d_greenhouse', 'd_watch'] },
    { id: 'd_watch', room: 'watch', x: 21, y: 22, links: ['d_greenhouse', 'd_boiler'] },
    { id: 'd_relay', room: 'relay', x: 49, y: 9, links: ['d_infirmary', 'd_hangar'] },
    { id: 'd_infirmary', room: 'infirmary', x: 36, y: 22, links: ['d_relay', 'd_hangar'] },
    { id: 'd_hangar', room: 'hangar', x: 48, y: 32, links: ['d_relay', 'd_infirmary'] },
  ],
  cameras: [
    { id: 'cam_spine', label: 'Spine', x: 27, y: 19.5 },
    { id: 'cam_west', label: 'West Hall', x: 13.5, y: 20.5 },
    { id: 'cam_cargo', label: 'Cargo', x: 31, y: 30.5 },
    { id: 'cam_east', label: 'East Hall', x: 40, y: 19.5 },
  ],
  spawn: { x: 27, y: 8 },
  emergency: { x: 27, y: 8 },
  monitors: 'watch_console',
  ops: 'control_table',
  sabotage: { lights: 'depot_lights', comms: 'relay_tuner', reactor: ['boiler_pad_a', 'boiler_pad_b'], hull: ['hull_control', 'hull_hangar'] },
  tasks: [
    { id: 'swipe_badge', name: 'Swipe Badge', kind: 'common', stages: [{ station: 'control_badge', minigame: 'swipe', minMs: 900 }] },
    { id: 'reroute_power', name: 'Reroute Power', kind: 'common', stages: [
      { station: 'boiler_wires', minigame: 'wires', minMs: 1200 },
      { station: 'lodge_wires', minigame: 'wires', minMs: 1200 },
    ] },
    { id: 'calibrate_dials', name: 'Calibrate Dials', kind: 'short', stages: [{ station: 'boiler_dials', minigame: 'dials', minMs: 1500 }] },
    { id: 'align_antenna', name: 'Align Antenna', kind: 'short', stages: [{ station: 'relay_antenna', minigame: 'antenna', minMs: 1200 }] },
    { id: 'sort_samples', name: 'Sort Samples', kind: 'short', stages: [{ station: 'infirmary_samples', minigame: 'sort', minMs: 2000 }] },
    { id: 'purge_water', name: 'Purge Water Filter', kind: 'short', stages: [{ station: 'greenhouse_filter', minigame: 'purge', minMs: 1500 }] },
    { id: 'bleed_valve', name: 'Bleed Valve', kind: 'short', stages: [{ station: 'depot_valve', minigame: 'pressure', minMs: 1500 }] },
    { id: 'deice_hangar', name: 'De-ice Hangar', kind: 'short', visual: 'lever', stages: [{ station: 'hangar_lever', minigame: 'lever', minMs: 2500 }] },
    { id: 'bio_scan', name: 'Bio Scan', kind: 'long', visual: 'scan', stages: [{ station: 'infirmary_scanner', minigame: 'scan', minMs: 9500 }] },
    { id: 'fuel_boiler', name: 'Fuel Boiler', kind: 'long', stages: [
      { station: 'depot_fuel', minigame: 'fuel_fetch', minMs: 2500 },
      { station: 'boiler_fuel', minigame: 'fuel_pour', minMs: 2500 },
    ] },
    { id: 'sync_grow', name: 'Sync Grow Data', kind: 'long', stages: [
      { station: 'greenhouse_terminal', minigame: 'download', minMs: 7500 },
      { station: 'control_uplink', minigame: 'upload', minMs: 7500 },
    ] },
  ],
};

export const MAPS: Record<MapDef['id'], MapDef> = { kelp: KELP, ridge: RIDGE };

export function stationById(map: MapDef, id: string): StationDef {
  const s = map.stations.find((st) => st.id === id);
  if (!s) throw new Error(`unknown station ${id} on ${map.id}`);
  return s;
}

/** Station centre in world units (stations are given as tile cells). */
export function stationPoint(map: MapDef, id: string): Point {
  const s = stationById(map, id);
  return { x: s.x + 0.5, y: s.y + 0.5 };
}
