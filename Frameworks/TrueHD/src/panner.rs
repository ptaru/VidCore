//! ETSI TS 103 448 §§5.1–5.4. Work in normalised room coordinates, front at y=0.
//! Speaker indices follow the two Core Audio Atmos layouts, including the LFE hole.
use std::f64::consts::FRAC_PI_2;
use truehd::structs::oamd::{ObjectRenderInfo, TrimElement};

pub type Gains = [f32; 16];
type Point = [f64; 3];
type Vector = [f64; 16];

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Layout {
    Seven,
    Nine,
}
impl Layout {
    pub fn count(self) -> usize {
        if self == Self::Seven {
            12
        } else {
            16
        }
    }

    // A.5 with the wide and top side pairs from A.9 for the 9.1.6 extension.
    fn targets(self) -> [Point; 16] {
        let mut t = [
            [0., 0., 0.],
            [1., 0., 0.],
            [0.5, 0., 0.],
            [0.; 3],
            [0., 0.5, 0.],
            [1., 0.5, 0.],
            [0., 1., 0.],
            [1., 1., 0.],
            [0., 0.2929, 0.],
            [1., 0.2929, 0.],
            [0.25, 0.25, 1.],
            [0.75, 0.25, 1.],
            [0.25, 0.5, 1.],
            [0.75, 0.5, 1.],
            [0.25, 0.75, 1.],
            [0.75, 0.75, 1.],
        ];
        if self == Self::Seven {
            t.copy_within(10..12, 8);
            t.copy_within(14..16, 10);
        }
        t
    }

    pub fn bed(self, label: usize) -> Option<Gains> {
        // Table 6. The middle height pair folds equally into front and back.
        let mut result = [0.; 16];
        let index = match label {
            0..=7 => label,
            16 => 3,
            8..=13 if self == Self::Nine => label + 2,
            14 | 15 if self == Self::Nine => label - 6,
            8 | 9 => label,
            10 | 11 => {
                result[label - 2] = std::f32::consts::FRAC_1_SQRT_2;
                result[label] = result[label - 2];
                return Some(result);
            }
            12 | 13 => label - 2,
            14 | 15 => label - 14,
            _ => return None,
        };
        result[index] = 1.;
        Some(result)
    }
}

// A channel's one-dimensional basis is a half cosine on either side,
// constant beyond an outer target. Other rows/planes cannot split that span.
#[derive(Clone, Copy, Default)]
struct Basis {
    at: f64,
    left: Option<f64>,
    right: Option<f64>,
}
impl Basis {
    fn weight(self, x: f64) -> f64 {
        let neighbour = if x < self.at { self.left } else { self.right };
        let Some(edge) = neighbour else { return 1. };
        let d = (x - self.at) / (edge - self.at);
        if d >= 1. {
            0.
        } else {
            (FRAC_PI_2 * d).cos()
        }
    }
}

fn excluded(i: usize, zone: u8) -> bool {
    match zone {
        1 => matches!(i, 6 | 7 | 19),
        2 => matches!(i, 4 | 5 | 8 | 9),
        3 => matches!(i, 0 | 1 | 4 | 5 | 8 | 9),
        4 => matches!(i, 4..=9 | 19),
        5 => matches!(i, 0..=2 | 8 | 9),
        _ => false,
    }
}

fn snap(p: Point, zone: u8, elevation: bool) -> Point {
    // A.9 candidates in tie-breaking order, including targets absent from
    // either playback layout. LFE never participates in positional panning.
    let t = Layout::Nine.targets();
    let mut best = f64::INFINITY;
    let mut result = p;
    for i in [
        2, 17, 14, 18, 15, 12, 20, 13, 10, 21, 11, 6, 19, 7, 4, 5, 8, 9, 0, 1, 22, 23,
    ] {
        let q = match i {
            17 => [0.5, 0., -1.],
            18 => [0.5, 0.75, 1.],
            19 => [0.5, 1., 0.],
            20 => [0.5, 0.5, 1.],
            21 => [0.5, 0.25, 1.],
            22 => [0., 0., -1.],
            23 => [1., 0., -1.],
            _ => t[i],
        };
        if excluded(i, zone) || (!elevation && q[2] != 0.) {
            continue;
        }
        let d =
            (p[0] - q[0]).powi(2) / 16. + 4. * (p[1] - q[1]).powi(2) + 32. * (p[2] - q[2]).powi(2);
        if d < best {
            best = d;
            result = q
        }
    }
    result
}

fn normalise(values: &mut Vector) {
    let norm = values.iter().map(|v| v * v).sum::<f64>().sqrt().max(1e-5);
    for v in values {
        *v /= norm;
    }
}

fn extent(x: f64) -> f64 {
    if x < 1e-5 {
        0.
    } else if x <= 0.2 {
        1.5 * x
    } else if x <= 0.5 {
        (14. * x - 1.) / 6.
    } else if x <= 0.75 {
        3.2 * x - 0.6
    } else {
        4. * x - 1.2
    }
}

struct Field {
    axes: [[Basis; 3]; 16],
    active: u16,
    surrounds: usize,
    heights: usize,
}
impl Field {
    fn new(layout: Layout, zone: u8, elevation: bool) -> Self {
        let t = layout.targets();
        let mut field = Self {
            axes: Default::default(),
            active: 0,
            surrounds: 0,
            heights: 0,
        };
        for (i, q) in t.iter().enumerate().take(layout.count()) {
            if i == 3 || (q[2] > 0. && !elevation) || (q[2] == 0. && excluded(i, zone)) {
                continue;
            }
            field.active |= 1 << i;
            if q[2] > 0. {
                field.heights += 1
            } else if i >= 4 {
                field.surrounds += 1
            }
        }
        for i in field.indices() {
            for axis in 0..3 {
                let mut b = Basis {
                    at: t[i][axis],
                    ..Default::default()
                };
                for j in field.indices() {
                    if t[i][axis + 1..] != t[j][axis + 1..] {
                        continue;
                    }
                    let u = t[j][axis];
                    if u < b.at {
                        b.left = Some(b.left.unwrap_or(0.).max(u))
                    }
                    if u > b.at {
                        b.right = Some(b.right.unwrap_or(1.).min(u))
                    }
                }
                field.axes[i][axis] = b;
            }
        }
        field
    }

    fn indices(&self) -> impl Iterator<Item = usize> + 'static {
        let mask = self.active;
        (0..16).filter(move |i| mask & (1 << i) != 0)
    }

    fn pan(&self, p: Point, size: Point, divergence: f64) -> Vector {
        let mut g = [0.; 16];
        let radius = (divergence * 0.5).min(p[0]).min(1. - p[0]);
        for i in self.indices() {
            let [x, y, z] = self.axes[i];
            let horizontal = if radius > 0. {
                x.weight(p[0] - radius) + x.weight(p[0] + radius)
            } else {
                x.weight(p[0])
            };
            g[i] = horizontal * y.weight(p[1]) * z.weight(p[2]);
        }
        if divergence > 0. {
            normalise(&mut g)
        } else if size.iter().any(|&s| s > 0.) {
            self.spread(p, size, &mut g)
        }
        g
    }

    // §5.2.3. Integrate each axis separately. The two endpoints also
    // contribute to the six room surfaces, with a separate normalisation.
    fn spread(&self, p: Point, size: Point, g: &mut Vector) {
        let scales = size.map(extent);
        let mut sorted = scales;
        sorted.sort_by(f64::total_cmp);
        let effective = (sorted[0] + 2. * sorted[1] + 6. * sorted[2]) / 9.;
        let power = 6. - (effective - 0.5).max(0.) * 4. / 2.3;
        let mut interior = [0.; 16];
        let mut walls = [0.; 16];
        let mut fade = 1.;
        let mut integrals = [[0.; 3]; 16];
        let mut ends = [[0.; 3]; 16];
        for (a, steps) in [19, 19, 7].into_iter().enumerate() {
            let centre = p[a].max(0.);
            let width = scales[a].max(2. / steps as f64);
            fade *= (centre.min(1. - centre) / width.max(0.2)).min(1.);
            for k in 0..=steps {
                let x = k as f64 / steps as f64;
                let proximity = 10f64.powf(-(1.5 * (x - centre) / width).powi(4));
                if proximity == 0. {
                    continue;
                }
                for i in self.indices() {
                    let v = (self.axes[i][a].weight(x) * proximity).powf(power);
                    integrals[i][a] += v;
                    if k == 0 || k == steps {
                        ends[i][a] += v
                    }
                }
            }
        }
        for i in self.indices() {
            let [x, y, z] = integrals[i];
            let [l, f, b] = ends[i];
            interior[i] = (x * y * z).powf(1. / power);
            walls[i] = l * y * z + f * x * z + b * x * y;
        }
        normalise(&mut interior);
        normalise(&mut walls);
        for i in self.indices() {
            walls[i] = (walls[i] + fade * interior[i]).powf(1. / power)
        }
        normalise(&mut walls);
        let (wide, point) = (FRAC_PI_2 * (effective / 0.2).min(1.)).sin_cos();
        for i in self.indices() {
            g[i] = point * g[i] + wide * walls[i]
        }
        normalise(g);
    }

    fn trim_db(&self, p: Point, trim: Option<&TrimElement>, object: usize) -> f64 {
        let cfg = match self.surrounds {
            0 => 0,
            1..=3 => 1,
            _ => 2,
        } + if self.heights > 0 { 6 } else { 0 };
        let surround = (self.surrounds.min(4) as f64) / 4.;
        let height = (self.heights.min(4) as f64) / 4.;
        if let Some(t) = trim {
            if t.b_disable_trim.get(object) == Some(&true) || t.global_trim_mode == 1 {
                return 0.;
            }
            if let Some(custom) = &t.trims[cfg] {
                if custom.b_disable_trim {
                    return 0.;
                }
                if !custom.b_default_trim {
                    return custom.trim_height.unwrap_or(0.) * p[2].abs()
                        + custom.trim_surround.unwrap_or(0.) * (2. * p[1]).min(1.);
                }
            }
        }
        let amount = (p[1] / 0.6 + ((p[2].abs() - 0.2) / 0.8).max(0.)).min(1.);
        amount * (-4.5 + 3. * surround + 1.5 * height)
    }
}

pub struct Panner {
    pub layout: Layout,
    fields: Vec<Field>,
}
impl Panner {
    pub fn new(layout: Layout) -> Self {
        let fields = (0..12).map(|i| Field::new(layout, i % 6, i >= 6)).collect();
        Self { layout, fields }
    }

    pub fn object(
        &self,
        damf: Point,
        info: &ObjectRenderInfo,
        divergence: f64,
        trim: Option<&TrimElement>,
        index: usize,
    ) -> Gains {
        let zone = match info.zone_constraints_idx {
            n @ 1..=5 => n,
            _ => 0,
        };
        let elevated = info.b_enable_elevation;
        let field = &self.fields[zone as usize + if elevated { 6 } else { 0 }];
        let [x, y, z] = damf;
        let mut p = [
            (1. + x) * 0.5,
            (1. - y) * 0.5,
            if elevated { z } else { 0. },
        ];
        // A full-width screen at the front pair gives identity screen scaling.
        let anchored = info.b_object_snap && !info.b_object_use_screen_ref;
        if anchored {
            p = snap(p, zone, elevated)
        }
        let gains = if anchored {
            field.pan(p, [0.; 3], 0.)
        } else {
            field.pan(p, info.object_size, divergence)
        };
        let scalar = 10f64.powf(field.trim_db(p, trim, index) / 20.);
        gains.map(|v| (v * scalar) as f32)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use truehd::structs::oamd::Trim;

    // Evaluate the room one dimension at a time. At each depth, select
    // its two enclosing planes, then the enclosing rows and speakers.
    fn reference_point(targets: &[(usize, Point)], p: Point, axis: usize) -> Vector {
        let mut knots: Vec<_> = targets.iter().map(|(_, q)| q[axis]).collect();
        knots.sort_by(f64::total_cmp);
        knots.dedup();
        let lo = knots
            .iter()
            .copied()
            .rfind(|&x| x <= p[axis])
            .unwrap_or(knots[0]);
        let hi = knots
            .iter()
            .copied()
            .find(|&x| x >= p[axis])
            .unwrap_or(*knots.last().unwrap());
        let angle = if hi == lo {
            0.
        } else {
            FRAC_PI_2 * (p[axis] - lo) / (hi - lo)
        };
        let mut gains = [0.; 16];
        for (knot, weight) in [(lo, angle.cos()), (hi, angle.sin())] {
            if weight == 0. {
                continue;
            }
            let group: Vec<_> = targets
                .iter()
                .copied()
                .filter(|(_, q)| q[axis] == knot)
                .collect();
            if axis == 0 {
                for (i, _) in group {
                    gains[i] += weight;
                }
            } else {
                for (gain, child) in gains.iter_mut().zip(reference_point(&group, p, axis - 1)) {
                    *gain += weight * child;
                }
            }
        }
        gains
    }

    #[test]
    fn enclosing_speaker_groups_agree_with_separable_panner() {
        for layout in [Layout::Seven, Layout::Nine] {
            for zone in 0..=5 {
                for elevation in [false, true] {
                    let field = Field::new(layout, zone, elevation);
                    let targets: Vec<_> =
                        field.indices().map(|i| (i, layout.targets()[i])).collect();
                    for i in 0..120 {
                        let p = [
                            ((i * 17) % 121) as f64 / 120.,
                            ((i * 31) % 121) as f64 / 120.,
                            ((i * 43) % 121) as f64 / 120.,
                        ];
                        for divergence in [0., 0.63] {
                            let radius = (divergence * 0.5_f64).min(p[0]).min(1. - p[0]);
                            let mut expected =
                                reference_point(&targets, [p[0] - radius, p[1], p[2]], 2);
                            if divergence > 0. {
                                let right =
                                    reference_point(&targets, [p[0] + radius, p[1], p[2]], 2);
                                for (left, right) in expected.iter_mut().zip(right) {
                                    *left += right;
                                }
                                normalise(&mut expected);
                            }
                            for (actual, expected) in
                                field.pan(p, [0.; 3], divergence).into_iter().zip(expected)
                            {
                                assert!(
                                    (actual - expected).abs() < 1e-9,
                                    "{p:?}, zone {zone}, divergence {divergence}"
                                );
                            }
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn routes_every_target_and_preserves_power() {
        for layout in [Layout::Seven, Layout::Nine] {
            let f = Field::new(layout, 0, true);
            for i in f.indices() {
                let result = f.pan(layout.targets()[i], [0.; 3], 0.);
                assert_eq!(result[i], 1.);
                assert_eq!(result.iter().sum::<f64>(), 1.);
            }
            // Cross the plane and row boundaries with extent and divergence.
            for index in 0..1440 {
                let p = [
                    (index % 12) as f64 / 11.,
                    ((index / 12) % 12) as f64 / 11.,
                    (index / 144) as f64 / 9.,
                ];
                for (size, div) in [([0.; 3], 0.), ([0.1, 0.45, 0.7], 0.), ([0.; 3], 0.7)] {
                    let g = f.pan(p, size, div);
                    assert_eq!(g[3], 0.);
                    assert!((g.iter().map(|v| v * v).sum::<f64>() - 1.).abs() < 1e-8);
                    assert!(g.iter().all(|v| *v >= 0.));
                }
            }
        }
    }

    #[test]
    fn size_matches_explicit_virtual_sources() {
        for layout in [Layout::Seven, Layout::Nine] {
            let field = Field::new(layout, 0, true);
            let targets: Vec<_> = field.indices().map(|i| (i, layout.targets()[i])).collect();
            let steps = [19, 19, 7];
            let mut sources = Vec::new();
            for x in 0..=19 {
                for y in 0..=19 {
                    for z in 0..=7 {
                        let indices = [x, y, z];
                        let point = std::array::from_fn(|a| indices[a] as f64 / steps[a] as f64);
                        let surfaces = (0..3)
                            .filter(|&a| indices[a] == 0 || indices[a] == steps[a])
                            .count();
                        sources.push((point, surfaces, reference_point(&targets, point, 2)));
                    }
                }
            }
            for point in [[0.37_f64, 0.68, 0.54], [0.05, 0.92, 0.97], [0., 0.5, 0.]] {
                // Known extent mappings exercise tiny, asymmetric and full-size sources.
                for (size, width) in [
                    ([0.01; 3], [0.015; 3]),
                    ([0.2, 0.5, 0.75], [0.3, 1., 1.8]),
                    ([1.; 3], [2.8; 3]),
                ] {
                    let mut sorted = width;
                    sorted.sort_by(f64::total_cmp);
                    let extent = (sorted[0] + 2. * sorted[1] + 6. * sorted[2]) / 9.;
                    let exponent = 6. - (extent - 0.5).max(0.) * 4. / 2.3;
                    let width =
                        std::array::from_fn::<_, 3, _>(|a| width[a].max(2. / steps[a] as f64));
                    let fade: f64 = (0..3)
                        .map(|a| (point[a].min(1. - point[a]) / width[a].max(0.2)).min(1.))
                        .product();
                    let mut volume = [0.; 16];
                    let mut surface = [0.; 16];
                    for (source, surfaces, gains) in &sources {
                        let distance: f64 = (0..3)
                            .map(|a| (1.5 * (source[a] - point[a]) / width[a]).powi(4))
                            .sum();
                        let weight = 10f64.powf(-distance);
                        for i in 0..16 {
                            let contribution = (weight * gains[i]).powf(exponent);
                            volume[i] += contribution;
                            surface[i] += *surfaces as f64 * contribution;
                        }
                    }
                    volume = volume.map(|g| g.powf(1. / exponent));
                    normalise(&mut volume);
                    normalise(&mut surface);
                    let mut spread = std::array::from_fn(|i| {
                        (surface[i] + fade * volume[i]).powf(1. / exponent)
                    });
                    normalise(&mut spread);
                    let angle = FRAC_PI_2 * (extent / 0.2).min(1.);
                    let direct = reference_point(&targets, point, 2);
                    let mut expected =
                        std::array::from_fn(|i| angle.cos() * direct[i] + angle.sin() * spread[i]);
                    normalise(&mut expected);
                    for (actual, expected) in field.pan(point, size, 0.).into_iter().zip(expected) {
                        assert!((actual - expected).abs() < 1e-9, "{point:?} {size:?}");
                    }
                }
            }
        }
    }

    #[test]
    fn iso_power_and_divergence() {
        let field = Field::new(Layout::Seven, 0, true);
        let g = field.pan([0.5, 0.25, 0.], [0.; 3], 0.);
        assert!((g[2] - std::f64::consts::FRAC_1_SQRT_2).abs() < 1e-9);
        assert!((g[4] - 0.5).abs() < 1e-9 && (g[5] - 0.5).abs() < 1e-9);
        let g = field.pan([0.5, 0., 0.], [1.; 3], 1.);
        assert_eq!(g[2], 0.);
        assert!((g[0] - std::f64::consts::FRAC_1_SQRT_2).abs() < 1e-9 && g[0] == g[1]);
        let wide = field.pan([0.5, 0.5, 0.5], [1.; 3], 0.);
        assert!(field.indices().all(|i| wide[i] > 0.));
    }

    #[test]
    fn moving_object_crosses_side_and_height_boundaries() {
        let info = ObjectRenderInfo {
            b_enable_elevation: true,
            ..Default::default()
        };
        for layout in [Layout::Seven, Layout::Nine] {
            let panner = Panner::new(layout);
            let targets: Vec<_> = Field::new(layout, 0, true)
                .indices()
                .map(|i| (i, layout.targets()[i]))
                .collect();
            let mut previous: Option<Gains> = None;
            for step in 0..=1000 {
                let t = f64::from(step) / 1000.;
                let height = (std::f64::consts::PI * t).sin();
                let gains = panner.object([2. * t - 1., 1. - 2. * t, height], &info, 0., None, 0);
                let reference = reference_point(&targets, [t, t, height], 2);
                for (i, gain) in gains.iter().enumerate() {
                    assert!((f64::from(*gain) - reference[i]).abs() < 1e-6);
                    if let Some(last) = previous {
                        assert!((*gain - last[i]).abs() < 0.02);
                    }
                }
                previous = Some(gains);
            }
        }
    }

    #[test]
    fn snap_ignores_extent_and_divergence() {
        let p = Panner::new(Layout::Seven);
        let mut info = ObjectRenderInfo {
            b_object_snap: true,
            object_size: [1.; 3],
            ..Default::default()
        };
        let g = p.object([-0.45, 0.55, 0.92], &info, 1., None, 0);
        assert_eq!(g[8], 1.);
        info.b_object_use_screen_ref = true;
        assert!(p.object([-0.45, 0.55, 0.92], &info, 1., None, 0)[8] < 1.);
    }

    #[test]
    fn zone_filters_before_panning_and_selects_trims() {
        for layout in [Layout::Seven, Layout::Nine] {
            for zone in 1..=5 {
                let f = Field::new(layout, zone, false);
                let g = f.pan([0.6, 0.7, 0.], [0.4; 3], 0.);
                for (i, v) in g.iter().enumerate() {
                    if excluded(i, zone) || layout.targets()[i][2] == 1. {
                        assert_eq!(*v, 0.)
                    }
                }
                assert!((g.iter().map(|v| v * v).sum::<f64>() - 1.).abs() < 1e-9);
            }
        }
        let rear = [0., 1., 0.];
        let f = Field::new(Layout::Seven, 0, false);
        assert_eq!(f.trim_db(rear, None, 0), -1.5);
        let mut t = TrimElement {
            global_trim_mode: 2,
            ..Default::default()
        };
        t.trims[2] = Some(Trim {
            b_default_trim: false,
            trim_surround: Some(-6.),
            ..Default::default()
        });
        assert_eq!(f.trim_db([0., 0.25, 0.], Some(&t), 0), -3.);
        t.b_disable_trim = vec![true];
        assert_eq!(f.trim_db(rear, Some(&t), 0), 0.);
        let top = Field::new(Layout::Nine, 0, true);
        t.trims[8] = Some(Trim {
            b_default_trim: false,
            trim_height: Some(-4.),
            ..Default::default()
        });
        assert_eq!(top.trim_db([0., 1., 0.75], Some(&t), 1), -3.);
    }
}
