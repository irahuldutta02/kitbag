//! Where a window goes for each window command.

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct Frame {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Clone, Copy, PartialEq, uniffi::Enum)]
pub enum WindowPlace {
    LeftHalf,
    RightHalf,
    TopHalf,
    BottomHalf,
    TopLeft,
    TopRight,
    BottomLeft,
    BottomRight,
    LeftThird,
    CenterThird,
    RightThird,
    Maximize,
    Center,
}

/// The window's new frame on its screen. `y` grows downwards, as in the Accessibility API.
#[uniffi::export]
pub fn place_window(place: WindowPlace, window: Frame, screen: Frame) -> Frame {
    use WindowPlace::*;
    // Left, top, width and height as parts of the screen.
    let (x, y, w, h) = match place {
        LeftHalf => (0.0, 0.0, 0.5, 1.0),
        RightHalf => (0.5, 0.0, 0.5, 1.0),
        TopHalf => (0.0, 0.0, 1.0, 0.5),
        BottomHalf => (0.0, 0.5, 1.0, 0.5),
        TopLeft => (0.0, 0.0, 0.5, 0.5),
        TopRight => (0.5, 0.0, 0.5, 0.5),
        BottomLeft => (0.0, 0.5, 0.5, 0.5),
        BottomRight => (0.5, 0.5, 0.5, 0.5),
        LeftThird => (0.0, 0.0, 1.0 / 3.0, 1.0),
        CenterThird => (1.0 / 3.0, 0.0, 1.0 / 3.0, 1.0),
        RightThird => (2.0 / 3.0, 0.0, 1.0 / 3.0, 1.0),
        Maximize => (0.0, 0.0, 1.0, 1.0),
        Center => {
            let (w, h) = (window.width.min(screen.width), window.height.min(screen.height));
            return Frame {
                x: (screen.x + (screen.width - w) / 2.0).round(),
                y: (screen.y + (screen.height - h) / 2.0).round(),
                width: w,
                height: h,
            };
        }
    };
    // Edges are rounded, not sizes, so neighbours meet without a gap.
    let (left, top) = ((screen.x + x * screen.width).round(), (screen.y + y * screen.height).round());
    Frame {
        x: left,
        y: top,
        width: (screen.x + (x + w) * screen.width).round() - left,
        height: (screen.y + (y + h) * screen.height).round() - top,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn neighbours_meet_and_fill_the_screen() {
        let screen = Frame { x: -1000.0, y: 25.0, width: 1001.0, height: 775.0 };
        let win = Frame { x: 0.0, y: 0.0, width: 400.0, height: 300.0 };
        let at = |p| place_window(p, win, screen);
        for row in [
            vec![WindowPlace::LeftHalf, WindowPlace::RightHalf],
            vec![WindowPlace::LeftThird, WindowPlace::CenterThird, WindowPlace::RightThird],
        ] {
            let mut edge = screen.x;
            for p in row {
                assert_eq!(at(p).x, edge);
                edge += at(p).width;
            }
            assert_eq!(edge, screen.x + screen.width);
        }
        assert_eq!(at(WindowPlace::Maximize), screen);
        let c = at(WindowPlace::Center);
        assert_eq!((c.width, c.height), (400.0, 300.0));
        // A window larger than the screen is shrunk to fit.
        let big = place_window(WindowPlace::Center, Frame { width: 5000.0, ..win }, screen);
        assert_eq!((big.x, big.width), (screen.x, screen.width));
    }
}
